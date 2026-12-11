defmodule ForgeWeb.AccessWordsTest do
  @moduledoc """
  The words and the form of access (`docs/design/ui.md` § Access): `ForgeWeb.AccessWords` says what a
  job asks for and holds, `ForgeWeb.GrantParams` reads the sheet's form into what
  `Forge.Grants.grant/4` takes and refuses what the page did not offer, and `Forge.Grants.Words`
  says the `access.*` events in Activity. Pure: structs, no database.

  What these guard: a name a job wrote is drawn as written and never resolved; the form refuses a
  project that is not the decider's, a level an area does not have and a key it does not carry; and
  a request for tickets is never opened as asked.
  """

  use ForgeTest.Case, tier: :unit

  alias Forge.Grants.{Grant, Request}
  alias Forge.Tokens.Areas
  alias ForgeWeb.{AccessWords, Format, GrantParams}

  defp request(attrs \\ %{}) do
    struct!(
      Request,
      Map.merge(
        %{
          reason: "why",
          reach: :project,
          projects: [],
          tickets: [],
          areas: %{},
          git_access: :none,
          git_ticket: nil,
          status: :open
        },
        attrs
      )
    )
  end

  defp grant(attrs \\ %{}) do
    struct!(
      Grant,
      Map.merge(
        %{
          reach: :project,
          areas: Areas.build(%{}),
          git_access: :none,
          how: :unasked,
          granter: %{email: "ana@example.com"},
          grant_projects: []
        },
        attrs
      )
    )
  end

  describe "AccessWords" do
    test "the queue's sentence says what is asked, as the job wrote it" do
      assert AccessWords.sentence(request()) == "The job asks for more access."

      assert AccessWords.sentence(
               request(%{
                 reach: :projects,
                 projects: ["sundive", "<b>x</b>"],
                 areas: %{"documents" => "write", "tickets" => "read"},
                 git_access: :developer
               })
             ) ==
               "The job asks to reach sundive, <b>x</b>, write documents and " <>
                 "push any open ticket's branch."

      assert AccessWords.chat_sentence(request(%{reach: :every_project})) ==
               "This chat asks to reach every project."
    end

    test "a ticket is said as the product says one, and any other name as written" do
      assert AccessWords.ticket_words("sundive#12") == "#12 in sundive"
      assert AccessWords.ticket_words("not a ticket") == "not a ticket"

      assert AccessWords.sentence(request(%{reach: :tickets, tickets: ["sundive#12"]})) =~
               "reach #12 in sundive"
    end

    test "what it holds before a grant, and through one" do
      assert AccessWords.holds("game", nil) =~ "reads game only"
      assert AccessWords.holds("game", nil) =~ "holds no grant yet"

      held = AccessWords.holds("game", grant(%{areas: Areas.build(%{documents: :write})}))
      assert held =~ "ana@example.com's grant"
      assert held =~ "Write: documents"
    end

    test "how it was decided, and what a refusal says" do
      assert AccessWords.how(:as_asked) == "as it asked"
      assert AccessWords.how(grant(%{how: :changed})) == "changed from what it asked"
      assert AccessWords.how(:unasked) == "unasked"

      assert AccessWords.decided(request(%{status: :refused, comment: "no"}), "bo@x") ==
               "Refused by bo@x: no"

      assert AccessWords.decided(request(%{status: :refused}), "bo@x") == "Refused by bo@x."
      assert AccessWords.decided(request(%{status: :granted}), "bo@x") == "Granted by bo@x."
      assert AccessWords.decided(request(), "bo@x") == "Not decided yet."
    end

    test "the admin row says it moves the default branch, and what it applies to" do
      assert {"admin", "Also push trunk"} = List.last(AccessWords.git_rows("trunk"))
      assert length(AccessWords.git_rows(nil)) == 5
      assert AccessWords.admin_warning("trunk") =~ "move trunk"
      assert AccessWords.admin_warning("trunk") =~ "administrator"
    end
  end

  describe "AccessWords, the lines the screens draw" do
    test "what it asks for is a reach, what it may and the git it wants, one line" do
      assert %{reach: "its own project", git: nil} = AccessWords.asked(request())
      assert %{reach: "every project"} = AccessWords.asked(request(%{reach: :every_project}))

      line = AccessWords.asked_line(request(%{git_access: :reader}))
      assert line =~ "Reaches its own project" and line =~ "Git: read every branch"
      refute AccessWords.asked_line(request()) =~ "Git:"
    end

    test "git is worded at every level of what a job asks for" do
      sentence = fn attrs -> AccessWords.sentence(request(attrs)) end

      assert sentence.(%{git_access: :branch}) =~ "write one ticket's branch"
      assert sentence.(%{git_access: :branch, git_ticket: "sundive#3"}) =~ "write #3 in sundive's"
      assert sentence.(%{git_access: :admin}) =~ "push any open ticket's branch and main"
    end

    test "what a grant gives is one line, with its git said by level" do
      line = fn attrs -> AccessWords.grant_line("game", grant(attrs)) end

      assert line.(%{}) =~ "Reaches game, its own project"
      refute line.(%{}) =~ "Git:"
      assert line.(%{git_access: :reader}) =~ "Git: "
      assert line.(%{git_access: :admin}) =~ "Git: push any open ticket's branch and main"

      assert line.(%{git_access: :branch, git_ticket: %{number: 7}}) =~
               "Git: write #7's branch"
    end

    test "what every job holds, as three facts and as one line, before any grant" do
      assert %{reach: "game, its own project", git: "its own branch"} =
               AccessWords.facts("game", nil)

      assert %{reach: "every project ana@example.com is in"} =
               AccessWords.facts("game", grant(%{reach: :every_project}))

      default = AccessWords.default_line("game")
      assert default =~ "Reaches game, its own project" and default =~ "Git: its own branch"
    end

    test "who granted, what is recorded as them, the levels and the words of a decision gone" do
      grant = grant()

      assert AccessWords.granter(grant) == "ana@example.com"
      recorded = AccessWords.recorded(grant, "implementing #2")
      assert recorded =~ "ana@example.com via implementing #2"
      assert Enum.map([:none, :read, :write], &AccessWords.level_label/1) == ~w(none read write)
      assert AccessWords.gone() =~ "decided already"
      assert AccessWords.decided(request(%{status: :replaced}), "bo@x") == "Replaced by bo@x."
    end
  end

  describe "GrantParams, the form from a grant and from what was sent" do
    test "opens from the grant in force: its reach, projects, areas and git" do
      form =
        GrantParams.from_grant(
          grant(%{
            reach: :projects,
            grant_projects: [%{project_id: "p1"}, %{project_id: "p2"}],
            areas: Areas.build(%{documents: :write}),
            git_access: :developer,
            git_ticket_id: nil
          })
        )

      assert %{"reach" => "projects", "projects" => ["p1", "p2"], "git" => "developer"} = form
      assert form["areas"]["documents"] == "write" and form["areas"]["pages"] == "none"
      assert form["ticket"] == ""

      assert GrantParams.from_grant(grant(%{git_ticket_id: "t1"}))["ticket"] == "t1"
    end

    test "draws what was sent over the fresh form, and never trusts a shape it did not expect" do
      drawn = GrantParams.draw(%{"reach" => "every_project", "areas" => %{"pages" => "write"}})

      assert drawn["reach"] == "every_project" and drawn["areas"]["pages"] == "write"
      assert drawn["areas"]["tickets"] == "read" and drawn["projects"] == []

      odd = GrantParams.draw(%{"areas" => "junk", "projects" => "junk", "other" => "dropped"})
      assert odd["areas"] == GrantParams.fresh()["areas"] and odd["projects"] == []
      refute Map.has_key?(odd, "other")
    end
  end

  describe "GrantParams.parse/2" do
    @ctx %{
      projects: [%{id: "p1", name: "game"}, %{id: "p2", name: "sun"}],
      tickets: [%{id: "t1"}]
    }

    defp form(extra \\ %{}) do
      Map.merge(
        %{"reach" => "project", "areas" => %{"documents" => "write"}, "git" => "none"},
        extra
      )
    end

    test "reads a form into what the grant takes" do
      assert {:ok, %{reach: :project, projects: [], git: :none, git_ticket_id: nil, areas: areas}} =
               GrantParams.parse(form(), @ctx)

      assert areas.documents == :write and areas.tickets == :none

      assert {:ok, %{reach: :projects, projects: ["p1", "p2"], git: :branch, git_ticket_id: "t1"}} =
               GrantParams.parse(
                 form(%{
                   "reach" => "projects",
                   "projects" => ["p1", "p2", "p1"],
                   "git" => "branch",
                   "ticket" => "t1"
                 }),
                 @ctx
               )
    end

    test "refuses what the page did not offer rather than ignoring it" do
      for {extra, words} <- [
            {%{"reach" => "projects", "projects" => ["elsewhere"]}, "your own projects"},
            {%{"reach" => "projects", "projects" => []}, "at least one project"},
            {%{"reach" => "galaxy"}, "what it reaches"},
            {%{"git" => "root"}, "in git"},
            {%{"git" => "branch", "ticket" => "t9"}, "ticket"},
            {%{"git" => "branch"}, "ticket"},
            {%{"areas" => %{"nothing" => "read"}}, "no area"},
            {%{"areas" => %{"decisions" => "read"}}, "decisions"},
            {%{"smuggled" => "1"}, "smuggled"}
          ] do
        assert {:error, message} = GrantParams.parse(form(extra), @ctx), inspect(extra)
        assert message =~ words, "#{inspect(extra)} said #{message}"
      end

      assert {:error, _} = GrantParams.parse("not a map", @ctx)
    end

    test "a job's own project is the decider's only by the form's word, never by a name" do
      assert {:ok, %{reach: :every_project, projects: []}} =
               GrantParams.parse(form(%{"reach" => "every_project", "projects" => ["p1"]}), @ctx)
    end
  end

  describe "GrantParams, what the sheet opens with" do
    @ctx %{projects: [%{id: "p1", name: "game"}], tickets: [%{id: "t1", name: "game#3"}]}

    test "from nothing: its own project, every area read, git nothing" do
      fresh = GrantParams.fresh()
      assert fresh["reach"] == "project" and fresh["git"] == "none"
      assert fresh["areas"]["tickets"] == "read"
      assert fresh["areas"]["decisions"] == "none"
    end

    test "from a request: what was asked as far as the decider can grant it" do
      form =
        GrantParams.from_request(
          request(%{
            reach: :projects,
            projects: ["game", "elsewhere"],
            areas: %{"documents" => "write"},
            git_access: :branch,
            git_ticket: "game#3"
          }),
          @ctx
        )

      assert form["reach"] == "projects"
      assert form["projects"] == ["p1"]
      assert form["areas"]["documents"] == "write" and form["areas"]["tickets"] == "none"
      assert form["git"] == "branch" and form["ticket"] == "t1"
    end

    test "a request for tickets opens on the job's own project: it is never granted as asked" do
      assert GrantParams.from_request(request(%{reach: :tickets, tickets: ["game#3"]}), @ctx)[
               "reach"
             ] == "project"
    end

    test "names the job wrote that the decider is not in are unreachable, as written" do
      asked = request(%{reach: :projects, projects: ["game", "secret-project"]})
      assert GrantParams.unreachable(asked, @ctx) == ["secret-project"]
      assert GrantParams.unreachable(nil, @ctx) == []
    end

    test "the rows moved from the request are marked with what was asked" do
      asked = request(%{areas: %{"documents" => "write"}})
      form = GrantParams.from_request(asked, @ctx)
      assert GrantParams.marks(form, asked, @ctx) == %{reach: nil, areas: %{}, git: nil}

      moved = put_in(form, ["areas", "documents"], "read") |> Map.put("git", "reader")
      marks = GrantParams.marks(moved, asked, @ctx)
      assert marks.areas == %{"documents" => "asked: write"}
      assert marks.git == "asked: nothing beyond its own branch"

      assert GrantParams.marks(form, nil, @ctx) == %{reach: nil, areas: %{}, git: nil}
    end

    test "a refusal is said in the sheet's words, whatever its shape" do
      assert GrantParams.message({:not_grantable, ["a", "b"]}) =~ "a; b"
      assert GrantParams.message(:decided) =~ "decided this request first"
      assert GrantParams.message(:not_live) =~ "ended"
      assert GrantParams.message(:forbidden) =~ "member"
      assert GrantParams.message("said so") == "said so"
      assert GrantParams.message({:weird, 1}) == "That did not work."
    end
  end

  describe "Forge.Grants.Words.event/3 and Format.via/1" do
    defp bound(text), do: String.slice(text, 0, 20)

    test "the four events, with the agent's and the person's words bounded, never opened" do
      long = String.duplicate("z", 50)

      asked =
        Forge.Grants.Words.event(
          "access.requested",
          %{"reason" => long, "reach" => "projects", "projects" => ["x"], "replaces" => "r"},
          &bound/1
        )

      assert asked =~ "replacing its earlier request"
      assert asked =~ "reach x"
      assert asked =~ String.duplicate("z", 20)
      refute asked =~ String.duplicate("z", 21)

      granted =
        Forge.Grants.Words.event(
          "access.granted",
          %{
            "how" => "changed",
            "replaces" => "g",
            "covers" => %{"reach" => "every_project", "areas" => %{"documents" => "write"}}
          },
          &bound/1
        )

      assert granted =~ "changed from what it asked"
      assert granted =~ "replacing the earlier grant"
      assert granted =~ "every project the granter is in"
      assert granted =~ "Write: documents"

      assert Forge.Grants.Words.event("access.refused", %{"comment" => long}, &bound/1) =~
               "refused the request: "

      assert Forge.Grants.Words.event("access.refused", %{}, &bound/1) == "refused the request"
      assert Forge.Grants.Words.event("access.withdrawn", %{}, &bound/1) == "withdrew the grant"
    end

    test "an actor through a job is drawn via the job, and one through a token as before" do
      assert Format.via(%{
               "kind" => "user",
               "id" => "u",
               "via" => %{"id" => "t", "name" => "implementing #2", "job_id" => "j"}
             }) == "via implementing #2"

      assert Format.via(%{"kind" => "user", "via" => %{"id" => "t", "name" => "ci"}}) ==
               "via token ci"

      assert Format.via(%{"kind" => "user", "id" => "u"}) == nil
      assert Format.via(nil) == nil
    end
  end
end
