defmodule ForgeCore.ProposalTest do
  use ForgeTest.Case, tier: :unit

  alias ForgeCore.{Error, Proposal}

  describe "parse/1" do
    test "reads the H1 as the title and the rest as the body" do
      {:ok, proposal} =
        Proposal.parse(
          "# Extract the score table\n\nThe plan assumes a module that is not there."
        )

      assert proposal.title == "Extract the score table"
      assert proposal.body == "The plan assumes a module that is not there."
    end

    test "keeps the text it was given verbatim, so a proposal can be shown as written" do
      raw = "# Title\n\nBody with  odd   spacing.\n"
      {:ok, proposal} = Proposal.parse(raw)

      assert proposal.raw == raw
    end

    test "skips leading blank lines before the heading" do
      {:ok, proposal} = Proposal.parse("\n\n   \n# Title\n\nBody.")

      assert proposal.title == "Title"
    end

    test "accepts the indentation and closing hashes CommonMark allows" do
      {:ok, proposal} = Proposal.parse("   # Title ###\n\nBody.")

      assert proposal.title == "Title"
    end

    test "refuses a body that does not start with a heading" do
      assert {:error, [%Error{path: "title", message: message}]} =
               Proposal.parse("Just some prose about a thing.")

      assert message =~ "level-one heading"
    end

    # Front matter is what a *document* starts with, and a proposal is not one: the one key it
    # may hold is the ticket type it suggests. Written as its own case because the failure it
    # guards against is an agent reusing the document habit — an `outcome` here would be read as
    # nothing, and is refused and shown rather than silently ignored.
    test "refuses front matter holding anything but the three suggestions" do
      assert {:error, [%Error{path: "front_matter", message: message}]} =
               Proposal.parse("---\noutcome: done\n---\n\n# Title\n\nBody.")

      assert message =~ "only type:, priority: and depends:"

      assert {:error, [%Error{path: "front_matter"}]} =
               Proposal.parse("---\ntype: bug\noutcome: done\n---\n# Title\n\nBody.")
    end

    test "reads the ticket type it suggests from front matter" do
      {:ok, proposal} = Proposal.parse("\n---\ntype: bug\n---\n\n# Title\n\nBody.")
      assert {proposal.ticket_type, proposal.title, proposal.body} == {"bug", "Title", "Body."}

      assert {:ok, %Proposal{ticket_type: "bug"}} =
               Proposal.parse(~s(---\ntype: "bug"\n---\n# Title\n\nBody.))

      assert {:ok, %Proposal{ticket_type: nil}} = Proposal.parse("---\n---\n# Title\n\nBody.")

      # Blank lines inside the front matter, and an opening `---` with trailing spaces, are still
      # front matter with a type in it.
      assert {:ok, %Proposal{ticket_type: "bug"}} =
               Proposal.parse("---\n\ntype: bug\n\n---\n# Title\n\nBody.")

      assert {:ok, %Proposal{ticket_type: "bug", title: "Title"}} =
               Proposal.parse("---  \ntype: bug\n---\n# Title\n\nBody.")

      assert {:ok, %Proposal{ticket_type: nil}} = Proposal.parse("# Title\n\nBody.")
    end

    test "reads a suggested priority and dependencies, in any order" do
      {:ok, proposal} =
        Proposal.parse("---\ndepends: [44, 45]\npriority: high\ntype: bug\n---\n# Title\n\nBody.")

      assert {proposal.ticket_type, proposal.priority, proposal.depends} ==
               {"bug", :high, [44, 45]}

      assert {:ok, %Proposal{priority: :low, depends: []}} =
               Proposal.parse("---\npriority: \"Low\"\n---\n# Title\n\nBody.")

      assert {:ok, %Proposal{priority: :normal, ticket_type: nil}} =
               Proposal.parse("---\npriority: normal\n---\n# Title\n\nBody.")
    end

    test "reads a dependency as a list, a bare number or a #number" do
      for {text, expected} <- [
            {"[44, 45]", [44, 45]},
            {"44", [44]},
            {"#44", [44]},
            {"[#44, #45]", [44, 45]},
            {"[44, 44]", [44]}
          ] do
        assert {:ok, %Proposal{depends: ^expected}} =
                 Proposal.parse("---\ndepends: #{text}\n---\n# Title\n\nBody."),
               text
      end
    end

    # A suggestion is not worth refusing the proposal that carries it.
    test "ignores a priority or dependency that is not valid and stays readable" do
      assert {:ok, %Proposal{priority: nil, title: "Title"}} =
               Proposal.parse("---\npriority: urgent\n---\n# Title\n\nBody.")

      assert {:ok, %Proposal{priority: nil}} =
               Proposal.parse("---\npriority:\n---\n# Title\n\nBody.")

      # A ticket's number is a database integer: one past it names no ticket, and is dropped.
      for bad <- ["", "banana", "[]", "0", "-3", "4.5", "2147483648", "99999999999"] do
        assert {:ok, %Proposal{depends: []}} =
                 Proposal.parse("---\ndepends: #{bad}\n---\n# Title\n\nBody."),
               bad
      end

      # Items are read one by one: the valid ones stay.
      assert {:ok, %Proposal{depends: [44, 46]}} =
               Proposal.parse("---\ndepends: [44, soon, 0, 46]\n---\n# Title\n\nBody.")

      # The largest number a ticket can have is kept.
      assert {:ok, %Proposal{depends: [2_147_483_647]}} =
               Proposal.parse("---\ndepends: [2147483647, 2147483648]\n---\n# Title\n\nBody.")
    end

    test "refuses a repeated key and an unknown one, as a second type always was" do
      for front <- [
            "priority: high\npriority: low",
            "depends: 4\ndepends: 5",
            "type: a\ntype: b",
            "due: monday"
          ] do
        assert {:error, [%Error{path: "front_matter"}]} =
                 Proposal.parse("---\n#{front}\n---\n# Title\n\nBody."),
               front
      end
    end

    test "refuses a type that is not a name, and front matter that is not closed" do
      assert {:error, [%Error{path: "type"}]} =
               Proposal.parse("---\ntype: ../bug\n---\n# Title\n\nBody.")

      assert {:error, [%Error{path: "type"}]} =
               Proposal.parse("---\ntype:\n---\n# Title\n\nBody.")

      assert {:error, [%Error{path: "front_matter", message: message}]} =
               Proposal.parse("---\ntype: bug\n# Title\n\nBody.")

      assert message =~ "not closed"
    end

    # A `---` further down is a thematic break in the body, not front matter.
    test "only the first non-blank line opens front matter" do
      {:ok, proposal} = Proposal.parse("# Title\n\nBefore.\n\n---\n\nAfter.")
      assert proposal.ticket_type == nil
      assert proposal.body =~ "After."
    end

    test "refuses a deeper heading" do
      assert {:error, [%Error{path: "title"}]} = Proposal.parse("## Title\n\nBody.")
    end

    test "refuses an empty proposal" do
      assert {:error, [%Error{path: "", message: "a proposal is empty"}]} = Proposal.parse("")

      assert {:error, [%Error{path: "", message: "a proposal is empty"}]} =
               Proposal.parse("\n \n")
    end

    test "refuses a heading with no text" do
      assert {:error, errors} = Proposal.parse("#\n\nBody.")
      assert Enum.any?(errors, &(&1.path == "title"))
    end

    test "refuses a title with no body, because a title alone does not say what the work is" do
      assert {:error, [%Error{path: "body", message: message}]} = Proposal.parse("# Title\n")
      assert message =~ "what the work is"
    end

    test "reports an empty title and an empty body together" do
      assert {:error, errors} = Proposal.parse("# \t \n\n   \n")
      assert Enum.map(errors, & &1.path) == ["title", "body"]
    end

    test "never raises on anything it is handed" do
      for text <- ["﻿# Title\n\nBody.", "#", "# ", "\r\n# Title\r\n\r\nBody.", "####"] do
        assert match?({:ok, _}, Proposal.parse(text)) or
                 match?({:error, [_ | _]}, Proposal.parse(text))
      end
    end

    test "strips a byte order mark rather than failing on it" do
      assert {:ok, %Proposal{title: "Title"}} = Proposal.parse("﻿# Title\n\nBody.")
    end

    test "handles CRLF line endings" do
      assert {:ok, %Proposal{title: "Title", body: "Body."}} =
               Proposal.parse("# Title\r\n\r\nBody.")
    end
  end

  describe "parse!/1" do
    test "returns the proposal when it reads" do
      assert %Proposal{title: "Title"} = Proposal.parse!("# Title\n\nBody.")
    end

    test "raises with the reason when it does not" do
      assert_raise ArgumentError, ~r/level-one heading/, fn -> Proposal.parse!("no heading") end
    end
  end

  describe "to_document/1" do
    test "is the shape admit/3 stores as the ticket artifact" do
      {:ok, proposal} = Proposal.parse("# Title\n\nBody.")

      assert Proposal.to_document(proposal) == "# Title\n\nBody."
    end

    test "round-trips through parse/1" do
      {:ok, proposal} = Proposal.parse("# A title\n\nA body\n\nover two paragraphs.")
      {:ok, again} = proposal |> Proposal.to_document() |> Proposal.parse()

      assert again.title == proposal.title
      assert again.body == proposal.body
    end

    # The suggestion is kept in the stored text, because the text is all that is stored; the
    # ticket a proposal becomes is admitted from the title and body alone.
    test "writes every suggestion it has, and round-trips them" do
      {:ok, proposal} =
        Proposal.parse("---\npriority: high\ndepends: #7, 9\ntype: bug\n---\n# Title\n\nBody.")

      document = Proposal.to_document(proposal)
      assert document == "---\ntype: bug\npriority: high\ndepends: [7, 9]\n---\n# Title\n\nBody."

      assert {:ok, %Proposal{ticket_type: "bug", priority: :high, depends: [7, 9]}} =
               Proposal.parse(document)

      {:ok, plain} = Proposal.parse("# Title\n\nBody.")
      assert Proposal.to_document(plain) == "# Title\n\nBody."
    end

    test "keeps a suggested type as front matter, and round-trips it" do
      {:ok, proposal} = Proposal.parse("---\ntype: bug\n---\n# Title\n\nBody.")

      assert Proposal.to_document(proposal) == "---\ntype: bug\n---\n# Title\n\nBody."

      assert {:ok, %Proposal{ticket_type: "bug", title: "Title"}} =
               proposal |> Proposal.to_document() |> Proposal.parse()
    end
  end

  describe "lead/1" do
    test "is the body's first paragraph" do
      {:ok, proposal} =
        Proposal.parse(
          "# T\n\nWhat and why, in one go.\nStill the same one.\n\nDetail below.\n\nMore."
        )

      assert Proposal.lead(proposal) == "What and why, in one go.\nStill the same one."
    end

    test "is the whole body when it is one paragraph" do
      {:ok, proposal} = Proposal.parse("# T\n\nOnly this.")
      assert Proposal.lead(proposal) == "Only this."
    end
  end
end
