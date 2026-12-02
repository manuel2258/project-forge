defmodule Forge.Tokens.AreasTest do
  @moduledoc """
  The seven areas and what a level holds (`docs/design/tokens.md` § The areas): pure, so a unit.
  """

  use Forge.Case, tier: :unit

  alias Forge.Tokens.Areas

  describe "allows?/2" do
    test "write includes read, read does not include write, none holds nothing" do
      write = Areas.build(tickets: :write)
      read = Areas.build(tickets: :read)
      none = Areas.none()

      assert Areas.allows?(write, {:tickets, :read})
      assert Areas.allows?(write, {:tickets, :write})
      assert Areas.allows?(read, {:tickets, :read})
      refute Areas.allows?(read, {:tickets, :write})
      refute Areas.allows?(none, {:tickets, :read})
      refute Areas.allows?(nil, {:tickets, :read})
    end

    test "an area holds only itself" do
      areas = Areas.build(documents: :write)

      assert Areas.allows?(areas, {:documents, :write})

      for other <- Areas.areas() -- [:documents] do
        refute Areas.allows?(areas, {other, :read}), "#{other} read"
      end
    end
  end

  describe "levels/1 and Decisions" do
    test "Decisions offers none and write, every other area three levels" do
      assert Areas.levels(:decisions) == [:none, :write]

      for area <- Areas.areas() -- [:decisions],
          do: assert(Areas.levels(area) == [:none, :read, :write])
    end

    test "build drops Decisions read, and every key that is no area or no level" do
      areas =
        Areas.build(%{
          "decisions" => "read",
          "tickets" => "write",
          "pages" => "root",
          "admin" => "write",
          documents: :read
        })

      assert areas.decisions == :none
      assert areas.tickets == :write
      assert areas.pages == :none
      assert areas.documents == :read
      assert Areas.held(areas) == [tickets: :write, documents: :read]
    end

    test "the changeset refuses Decisions read" do
      refute Areas.changeset(%Areas{}, %{decisions: :read}).valid?
      assert Areas.changeset(%Areas{}, %{decisions: :write}).valid?
    end
  end

  describe "from_api_access/1" do
    test "none is no area, read is six reads and Decisions none, write is seven writes" do
      assert Areas.empty?(Areas.from_api_access(:none))

      read = Areas.from_api_access(:read)
      assert read.decisions == :none

      assert for(area <- Areas.areas() -- [:decisions], do: Areas.level(read, area)) ==
               List.duplicate(:read, 6)

      write = Areas.from_api_access(:write)
      assert for(area <- Areas.areas(), do: Areas.level(write, area)) == List.duplicate(:write, 7)
    end
  end

  describe "the words" do
    test "summary groups by level, writes first, and says none for nothing" do
      areas = Areas.build(tickets: :write, pages: :write, documents: :read, builds: :read)

      assert Areas.summary(areas) == "write: tickets, pages · read: documents, build copies"
      assert Areas.summary(Areas.none()) == "none"
    end

    test "a need reads as area: level" do
      assert Areas.words({:tickets, :write}) == "tickets: write"
      assert Areas.words({:builds, :read}) == "build copies: read"
    end
  end
end
