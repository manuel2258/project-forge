defmodule ForgeWeb.TokenParamsTest do
  @moduledoc """
  A token form's params read into what `Forge.Git.Tokens.issue/2` takes (`docs/design/ui.md` §
  Project settings › Tokens). The property worth pinning is that **a fresh form grants nothing**
  and that what a page did not offer is refused rather than ignored: the form is a request, and a
  hand-sent one can name anything.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeWeb.TokenParams

  @projects [%{id: "p1"}, %{id: "p2"}]
  @tickets [
    %{id: "k1", number: 1, branch: "ticket/1", project_id: "p1"},
    %{id: "k2", number: 7, branch: "ticket/7", project_id: "p2"}
  ]

  @person %{owner: :person, projects: @projects, tickets: @tickets}
  @project %{owner: :project, projects: [], tickets: [hd(@tickets)]}

  defp named(params \\ %{}) do
    TokenParams.fresh() |> Map.put("name", "ci") |> Map.merge(params)
  end

  describe "a fresh form" do
    test "grants nothing: every area none, git nothing, Register off, seven days" do
      fresh = TokenParams.fresh()

      assert Map.keys(fresh["areas"]) |> Enum.sort() ==
               ~w(builds decisions documents milestones pages schedules tickets)

      assert Enum.all?(Map.values(fresh["areas"]), &(&1 == "none"))
      assert fresh["git"] == "none"
      assert fresh["register"] == "false"
      assert fresh["days"] == "7"
      assert fresh["expiry"] == "days"
    end

    test "parses to a token with no area, which the changeset then refuses as allowing nothing" do
      assert {:ok, opts} = TokenParams.parse(named(), @person)

      assert opts[:git] == :none
      assert opts[:days] == 7
      assert Enum.all?(Map.values(opts[:areas]), &(&1 == :none))
      assert opts[:reach] == :every_project
      assert opts[:register_projects] == false
    end
  end

  describe "the name" do
    test "is required, trimmed, and at most 60 characters" do
      assert {:error, "Give the token a name" <> _} =
               TokenParams.parse(named(%{"name" => "  "}), @person)

      assert {:ok, opts} = TokenParams.parse(named(%{"name" => "  spaced  "}), @person)
      assert opts[:name] == "spaced"

      assert {:ok, _} = TokenParams.parse(named(%{"name" => String.duplicate("x", 60)}), @person)

      assert {:error, "A name is at most 60 characters."} =
               TokenParams.parse(named(%{"name" => String.duplicate("x", 61)}), @person)
    end
  end

  describe "the days" do
    test "one to 365, or never" do
      assert {:ok, opts} = TokenParams.parse(named(%{"days" => "365"}), @person)
      assert opts[:days] == 365

      assert {:ok, opts} =
               TokenParams.parse(named(%{"expiry" => "never", "days" => "x"}), @person)

      assert opts[:days] == :never

      for days <- ["0", "366", "7abc", "", "-1"] do
        assert {:error, "Days must be a whole number from 1 to 365."} =
                 TokenParams.parse(named(%{"days" => days}), @person)
      end

      assert {:error, _} = TokenParams.parse(named(%{"expiry" => "soon"}), @person)
    end
  end

  describe "the areas" do
    test "each at a level it has; an area the form did not name is none" do
      areas = %{"tickets" => "write", "documents" => "read", "decisions" => "write"}
      assert {:ok, opts} = TokenParams.parse(named(%{"areas" => areas}), @person)

      assert opts[:areas][:tickets] == :write
      assert opts[:areas][:documents] == :read
      assert opts[:areas][:decisions] == :write
      assert opts[:areas][:pages] == :none
    end

    test "Decisions has no read, and a level or an area that is not there is refused" do
      for areas <- [
            %{"decisions" => "read"},
            %{"tickets" => "admin"},
            %{"everything" => "write"},
            %{"tickets" => nil}
          ] do
        assert {:error, _} = TokenParams.parse(named(%{"areas" => areas}), @person)
      end
    end
  end

  describe "git" do
    test "one of the five, and anything else is refused" do
      for git <- ~w(none reader developer admin) do
        assert {:ok, opts} = TokenParams.parse(named(%{"git" => git}), @person)
        assert opts[:git] == String.to_existing_atom(git)
      end

      assert {:error, "Choose the git access."} =
               TokenParams.parse(named(%{"git" => "root"}), @person)
    end

    test "one ticket's branch is a ticket that was offered, and is named by id" do
      params = named(%{"git" => "branch", "ticket" => "k2"})
      assert {:ok, opts} = TokenParams.parse(params, @person)
      assert opts[:ticket_id] == "k2"
      assert opts[:ref] == "refs/heads/ticket/7"

      for ticket <- ["", "nope", "k3"] do
        assert {:error, "Choose the ticket" <> _} =
                 TokenParams.parse(named(%{"git" => "branch", "ticket" => ticket}), @person)
      end
    end

    test "on You the ticket must be in a project the chosen reach names" do
      chosen = %{"reach" => "projects", "projects" => ["p1"], "git" => "branch"}

      assert {:ok, opts} = TokenParams.parse(named(Map.put(chosen, "ticket", "k1")), @person)
      assert opts[:ticket_id] == "k1"

      assert {:error, "Choose the ticket" <> _} =
               TokenParams.parse(named(Map.put(chosen, "ticket", "k2")), @person)
    end
  end

  describe "reach, on You" do
    test "every project, with Register projects only if asked for" do
      assert {:ok, opts} = TokenParams.parse(named(%{"register" => "true"}), @person)
      assert opts[:reach] == :every_project
      assert opts[:register_projects] == true
    end

    test "chosen projects are among the viewer's, at least one" do
      params = named(%{"reach" => "projects", "projects" => ["p2", "p1", "p2"]})
      assert {:ok, opts} = TokenParams.parse(params, @person)
      assert opts[:reach] == :projects
      assert opts[:projects] == ["p2", "p1"]
      refute Keyword.has_key?(opts, :register_projects)
    end

    test "a project that is not the viewer's, none at all, and Register with chosen projects" do
      assert {:error, "Choose among your own projects."} =
               TokenParams.parse(
                 named(%{"reach" => "projects", "projects" => ["p1", "stranger"]}),
                 @person
               )

      for projects <- [[], nil, "p1", [1]] do
        assert {:error, "Choose at least one project."} =
                 TokenParams.parse(
                   named(%{"reach" => "projects", "projects" => projects}),
                   @person
                 )
      end

      assert {:error, "Registering projects" <> _} =
               TokenParams.parse(
                 named(%{"reach" => "projects", "projects" => ["p1"], "register" => "true"}),
                 @person
               )
    end

    test "tickets are not a choice on any form, and neither is any other reach" do
      for reach <- ["tickets", "project", "everything", nil] do
        assert {:error, "Choose what it reaches."} =
                 TokenParams.parse(named(%{"reach" => reach}), @person)
      end
    end
  end

  describe "a project's form" do
    test "reaches its project and offers neither a reach, nor projects, nor Register" do
      assert {:ok, opts} =
               TokenParams.parse(
                 named(%{"reach" => nil}) |> Map.drop(~w(reach projects register)),
                 @project
               )

      refute Keyword.has_key?(opts, :reach)
      refute Keyword.has_key?(opts, :register_projects)
      refute Keyword.has_key?(opts, :projects)

      for {key, value} <- [{"reach", "every_project"}, {"projects", ["p1"]}, {"register", "true"}] do
        params = named() |> Map.drop(~w(reach projects register)) |> Map.put(key, value)
        assert {:error, "That form has no " <> _} = TokenParams.parse(params, @project)
      end
    end

    test "one ticket's branch is a ticket of the project" do
      params =
        named(%{"git" => "branch", "ticket" => "k1"}) |> Map.drop(~w(reach projects register))

      assert {:ok, opts} = TokenParams.parse(params, @project)
      assert opts[:ref] == "refs/heads/ticket/1"

      assert {:error, _} = TokenParams.parse(Map.put(params, "ticket", "k2"), @project)
    end
  end

  test "a key the form does not have is refused on either page" do
    assert {:error, "That form has no \"tickets\"."} =
             TokenParams.parse(named(%{"tickets" => ["k1"]}), @person)

    assert {:error, "That form has no \"owner_id\"."} =
             TokenParams.parse(named(%{"owner_id" => "x"}), @person)
  end

  describe "draw" do
    test "lays what was sent over a fresh form, never dropping an area" do
      drawn =
        TokenParams.draw(%{"name" => "x", "areas" => %{"tickets" => "read"}, "nonce" => "n"})

      assert drawn["name"] == "x"
      assert drawn["areas"]["tickets"] == "read"
      assert drawn["areas"]["pages"] == "none"
      assert drawn["projects"] == []
      refute Map.has_key?(drawn, "nonce")
    end
  end

  describe "message" do
    test "says what a refusal from the operation was in the page's words" do
      assert TokenParams.message({:bad_days, 365}) == "Days must be a whole number from 1 to 365."
      assert TokenParams.message(:project_not_yours) == "Choose among your own projects."
      assert TokenParams.message(:forbidden) == "Only an administrator can do that."
      assert TokenParams.message(:other) == "That did not work."
    end
  end
end
