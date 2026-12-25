defmodule ForgeWeb.Components.DependsOnTest do
  @moduledoc """
  What a form's `depends` field and the pick of an inline picker are read as
  (`ForgeWeb.Components.DependsOn`): the pick is the browser's event, so what it says can be
  anything, and a reader of it must never raise.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeWeb.Components.DependsOn

  describe "fold/1" do
    test "appends a pick to what the form holds, once, and takes it out of the params" do
      assert DependsOn.fold(%{"depends" => "3", "depends_add" => "5"}) ==
               %{"depends" => "3,5"}

      assert DependsOn.fold(%{"depends" => "3,5", "depends_add" => "5"}) ==
               %{"depends" => "3,5"}
    end

    test "takes every number of a crafted pick, and nothing of one that is none" do
      assert DependsOn.fold(%{"depends" => "1", "depends_add" => "4,5"}) ==
               %{"depends" => "1,4,5"}

      assert DependsOn.fold(%{"depends" => "1", "depends_add" => "soon"}) == %{"depends" => "1"}
      assert DependsOn.fold(%{"depends" => "1", "depends_add" => ["4"]}) == %{"depends" => "1"}
    end

    test "leaves params with no pick as they are" do
      assert DependsOn.fold(%{"depends" => "1"}) == %{"depends" => "1"}
    end
  end

  describe "parse/1" do
    test "reads the numbers above zero, each once, and drops the rest" do
      assert DependsOn.parse("3, 3,x,0,-1, 7") == [3, 7]
      assert DependsOn.parse(nil) == []
    end
  end
end
