defmodule ForgeWeb.ErrorJSONTest do
  use ForgeWeb.ConnCase, tier: :integration

  test "renders 404" do
    assert ForgeWeb.ErrorJSON.render("404.json", %{}) == %{errors: %{detail: "Not Found"}}
  end

  test "renders 500" do
    assert ForgeWeb.ErrorJSON.render("500.json", %{}) ==
             %{errors: %{detail: "Internal Server Error"}}
  end
end
