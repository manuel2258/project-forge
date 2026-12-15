defmodule Forge.Credentials.Plans do
  @moduledoc """
  What size a credential counts as (`docs/design/credentials.md` § A credential's plan, ticket 116).

  A credential's owner names its **plan**, and the plan gives it a weight per window, as a multiple
  of Pro: the five-hour window's and the week's. **The numbers are the one table below**, read
  whenever a weight is needed, so changing the table changes every credential on that plan. They
  are from Anthropic's pricing page and help centre as of 2026-12-14, may change, and are updated by
  hand when someone notices; nothing in the release routine does it. Team's weekly multiple is not
  published and is assumed equal to its five-hour one; Ultra has no five-hour limit and is weighted
  10 on both windows (an approximation the note records).

  A credential with no plan set counts as Pro, 1 · 1, which is what makes a pool where no plan is
  set draw and pick as it did. A custom plan carries its owner's two numbers on the credential.

  **Pure**: a credential is anything with `:weight_plan`, `:weight_five_hour` and `:weight_weekly`.
  The weights decide two things, the weighted figure (`Forge.Credentials.gauge/2`) and the pick, and
  the screens say them; no rule, no API and no job reads them.
  """

  @plans ~w(pro max ultra team_standard team_premium custom)

  # Five-hour · weekly. The one table.
  @table %{
    "pro" => {1, 1},
    "max" => {5, 5},
    "ultra" => {10, 10},
    "team_standard" => {1.25, 1.25},
    "team_premium" => {6.25, 6.25}
  }

  @labels %{
    "pro" => "Pro",
    "max" => "Max",
    "ultra" => "Ultra",
    "team_standard" => "Team Standard",
    "team_premium" => "Team Premium",
    "custom" => "Custom"
  }

  # A window the lines draw, and the plan's weight for it.
  @windows ["five_hour", "seven_day"]

  @type plan :: String.t() | nil

  @doc """
  The plans a select offers for a harness, *not set* (nil) first. **A Codex credential has no
  published size against a Claude plan**, so it is offered *not set* and Custom only; the server
  refuses what the form would not offer (`Forge.Credentials.Credential`).
  """
  @spec offered(String.t() | nil) :: [plan()]
  def offered("codex"), do: [nil, "custom"]
  def offered(_harness), do: [nil | @plans]

  @doc """
  A plan as a select's option and a chip say it. A plan this table does not know — a row from a newer
  release — reads as *not set*, which is how `weights/1` counts it.
  """
  @spec label(plan()) :: String.t()
  def label(nil), do: "not set (counts as Pro)"
  def label(plan), do: Map.get(@labels, plan) || label(nil)

  @doc "A plan as the chip on a card says it: *Max*, *plan not set*."
  @spec chip_label(plan()) :: String.t()
  def chip_label(nil), do: "plan not set"
  def chip_label(plan), do: Map.get(@labels, plan) || chip_label(nil)

  @doc """
  The credential's weight for each window the lines draw, as floats, by window type. Not set, and a
  plan this table does not know — a row from a newer release — count as 1 · 1 rather than raising
  where a page is drawn.
  """
  @spec weights(map()) :: %{String.t() => float()}
  def weights(%{weight_plan: "custom"} = credential) do
    %{
      "five_hour" => number(credential.weight_five_hour),
      "seven_day" => number(credential.weight_weekly)
    }
  end

  def weights(%{weight_plan: plan}) do
    {five, week} = Map.get(@table, plan, {1, 1})
    %{"five_hour" => five * 1.0, "seven_day" => week * 1.0}
  end

  @doc "One window's weight."
  @spec weight(map(), String.t()) :: float()
  def weight(credential, type) when type in @windows, do: Map.fetch!(weights(credential), type)

  @doc """
  The credential's size for the pick: its five-hour weight, the window that runs out first in
  practice. Always above 0, since it is a divisor.
  """
  @spec size(map()) :: float()
  def size(credential), do: weight(credential, "five_hour")

  # A custom weight is a decimal from the database; one that is somehow absent counts as Pro's.
  defp number(%Decimal{} = decimal), do: Decimal.to_float(decimal)
  defp number(number) when is_number(number) and number > 0, do: number * 1.0
  defp number(_missing), do: 1.0

  @doc "A weight as text: `5`, `1.25`, `0.5`."
  @spec format(number() | Decimal.t()) :: String.t()
  def format(%Decimal{} = weight), do: weight |> Decimal.to_float() |> format()

  def format(weight) do
    weight
    |> Kernel.*(1.0)
    |> Float.round(2)
    |> Float.to_string()
    |> String.replace_suffix(".0", "")
  end

  @doc "The chip's second part, `5× · 5×`, or `counts as Pro` when no plan is set."
  @spec weights_text(map()) :: String.t()
  def weights_text(%{weight_plan: nil}), do: "counts as Pro"

  def weights_text(credential) do
    %{"five_hour" => five, "seven_day" => week} = weights(credential)
    "#{format(five)}× · #{format(week)}×"
  end

  @doc "What the settings row says a plan counts as, against Pro."
  @spec counts_text(map()) :: String.t()
  def counts_text(credential) do
    %{"five_hour" => five, "seven_day" => week} = weights(credential)
    "counts #{format(five)}× on the 5h line and #{format(week)}× on the week, against Pro"
  end

  @doc """
  A credential's plan for the event that records a change: `%{"plan", "five_hour", "weekly"}`, the
  weights as strings and nil unless custom.
  """
  @spec describe(map()) :: %{String.t() => String.t() | nil}
  def describe(credential) do
    %{
      "plan" => credential.weight_plan,
      "five_hour" => weight_text(credential.weight_five_hour),
      "weekly" => weight_text(credential.weight_weekly)
    }
  end

  defp weight_text(nil), do: nil

  defp weight_text(%Decimal{} = decimal),
    do: decimal |> Decimal.normalize() |> Decimal.to_string(:normal)

  defp weight_text(number), do: to_string(number)
end
