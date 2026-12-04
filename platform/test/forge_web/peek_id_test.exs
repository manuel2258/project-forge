defmodule ForgeWeb.PeekIdTest do
  @moduledoc """
  `ForgeWeb.Peek.id/3`: what keeps two rows of one list from sharing an id, which LiveView raises
  on (`docs/design/ui.md` § Reading an artifact).
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeWeb.Peek

  test "a name that needs nothing replaced is its own id, with the version when given" do
    assert Peek.id("docs", "deck") == "docs-deck"
    assert Peek.id("docs", "deck", 2) == "docs-deck-v2"
  end

  # `.` and `/` become `-`, so these would be one id without the hash of the name as it was.
  test "names that differ only in what is replaced do not share an id" do
    ids = for name <- ["a.md", "a-md", "a/md", "a md"], do: Peek.id("p", name)

    assert length(Enum.uniq(ids)) == 4
    assert Enum.all?(ids, &String.match?(&1, ~r/\A[A-Za-z0-9_-]+\z/))
  end

  test "the same name is the same id on every call, so a patch keeps the row" do
    assert Peek.id("p", "plan.md", 1) == Peek.id("p", "plan.md", 1)
    refute Peek.id("p", "plan.md", 1) == Peek.id("p", "plan.md", 2)
  end
end
