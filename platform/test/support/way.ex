defmodule ForgeTest.Way do
  @moduledoc """
  What a test does with the way forward's bar and sheet (`docs/design/ui.md` § The way forward):
  open the sheet, pick a way, take it. One definition of the ids, so that a page's test says what
  it does and not where the button is.

  The bar's *Other ways ▴* (or *Pick a way forward ▴*) is `#way-other`; the sheet is
  `#way-sheet`, its form `#way-sheet-form`, a row's radio is named `way` and its value is the way
  (`approve`, `reject`, `accept:<outcome>`, `to:<state>`, `jump:<state>`, `again`, `extend`,
  `hand:<state>`).
  """

  import ExUnit.Assertions
  import Phoenix.LiveViewTest

  @doc "Opens the sheet from the bar and asserts it is open. Returns the view."
  def open!(view) do
    view |> element("#way-bar #way-other") |> render_click()
    assert has_element?(view, "#way-sheet")
    view
  end

  @doc "Picks `way` in the open sheet, with `fields` typed under it (the form's change)."
  def pick(view, way, fields \\ %{}),
    do: view |> form("#way-sheet-form", Map.put(fields, "way", way)) |> render_change()

  @doc "Takes `way` from the open sheet with `fields` typed under it (the form's submit)."
  def take(view, way, fields \\ %{}),
    do: view |> form("#way-sheet-form", Map.put(fields, "way", way)) |> render_submit()

  @doc "Whether the sheet's one button is disabled."
  def take_disabled?(view), do: has_element?(view, "#way-sheet #way-take[disabled]")
end
