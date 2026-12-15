defmodule ForgeWeb.FilesHelpers do
  @moduledoc """
  Opening a row of a Files table (`ForgeWeb.Diff.Files`) from a LiveView test.

  A row opens in the browser: its `<details>` toggles and the list's hook pushes `open` with the
  path and the pair of commits the list was drawn at. `open_row/3` sends that same event, reading
  the pair off the list as the hook does, so a test goes through the component's own handler and not
  around it.
  """

  import Phoenix.LiveViewTest

  @doc "Opens `path`'s row of the list `list` (a selector), and returns the list as drawn after."
  @spec open_row(Phoenix.LiveViewTest.View.t(), String.t(), String.t()) :: String.t()
  def open_row(view, path, list \\ "#changes-files") do
    pair = pair(view, list)
    render_hook(element(view, list), "open", Map.put(pair, "path", path))
  end

  @doc "Closes `path`'s row, as the hook does when the reader folds it."
  @spec close_row(Phoenix.LiveViewTest.View.t(), String.t(), String.t()) :: String.t()
  def close_row(view, path, list \\ "#changes-files"),
    do: render_hook(element(view, list), "close", %{"path" => path})

  @doc ~s(`%{"base" => sha, "head" => sha}` as the list at `list` carries them.)
  @spec pair(Phoenix.LiveViewTest.View.t(), String.t()) :: %{String.t() => String.t()}
  def pair(view, list) do
    tree = view |> element(list) |> render() |> Floki.parse_fragment!()
    %{"base" => attr(tree, "data-base"), "head" => attr(tree, "data-head")}
  end

  defp attr(tree, name), do: tree |> Floki.attribute(name) |> List.first()
end
