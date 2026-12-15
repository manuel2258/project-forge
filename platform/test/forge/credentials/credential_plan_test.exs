defmodule Forge.Credentials.CredentialPlanTest do
  @moduledoc """
  What a change of plan accepts and refuses, as the changeset says it (`docs/design/credentials.md`
  § A credential's plan, ticket 116): a plan the form would not offer, and a Custom weight that is
  not a number above 0 and at most 100 with at most two decimals, is refused with the reason on the
  field it is about.
  """

  use ForgeTest.Case, tier: :unit

  alias Forge.Credentials.Credential

  defp change(attrs, harness \\ "claude_code", data \\ %{}) do
    Credential.plan_changeset(struct(Credential, Map.merge(%{harness: harness}, data)), attrs)
  end

  defp errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {message, _opts} -> message end)
  end

  describe "a named plan" do
    test "is taken, and keeps no weights" do
      changeset = change(%{"weight_plan" => "max"})
      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :weight_plan) == "max"
    end

    test "clears the custom weights a credential held before" do
      changeset =
        change(%{"weight_plan" => "max"}, "claude_code", %{
          weight_plan: "custom",
          weight_five_hour: Decimal.new(2),
          weight_weekly: Decimal.new(3)
        })

      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :weight_five_hour) == nil
      assert Ecto.Changeset.get_field(changeset, :weight_weekly) == nil
    end

    test "a plan that is not one of the six is refused, on the plan" do
      changeset = change(%{"weight_plan" => "platinum"})
      refute changeset.valid?
      assert %{weight_plan: ["is not a plan this credential may be on"]} = errors(changeset)
    end

    test "a named plan is refused on a Codex credential, which is offered Custom only" do
      for plan <- ~w(pro max ultra team_standard team_premium) do
        refute change(%{"weight_plan" => plan}, "codex").valid?, plan
      end

      assert change(
               %{"weight_plan" => "custom", "weight_five_hour" => "2", "weight_weekly" => "2"},
               "codex"
             ).valid?
    end

    test "an empty plan is not set, and clears the plan it replaces" do
      changeset = change(%{"weight_plan" => ""}, "claude_code", %{weight_plan: "max"})
      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :weight_plan) == nil
    end

    test "weights typed beside a plan that is not Custom are not read, whatever they say" do
      changeset = change(%{"weight_plan" => "pro", "weight_five_hour" => "abc"})
      assert changeset.valid?
    end
  end

  describe "custom" do
    defp custom(five, week),
      do:
        change(%{"weight_plan" => "custom", "weight_five_hour" => five, "weight_weekly" => week})

    test "takes two numbers above 0 and at most 100 with at most two decimals" do
      for {five, week} <- [{"0.01", "100"}, {"6.25", "1.5"}, {"1.50", "100.00"}, {"3", "7"}] do
        assert custom(five, week).valid?, "#{five} · #{week}"
      end
    end

    test "refuses 0 and a negative, on the box it is about" do
      assert %{weight_five_hour: ["must be above 0"]} = errors(custom("0", "1"))
      assert %{weight_weekly: ["must be above 0"]} = errors(custom("1", "-1"))
    end

    test "refuses more than 100, which 100.01 is" do
      assert %{weight_five_hour: ["must be at most 100"]} = errors(custom("100.01", "1"))
    end

    test "refuses a third decimal" do
      assert %{weight_weekly: ["takes at most two decimals"]} = errors(custom("1", "1.234"))
    end

    test "refuses what is not a number, in words" do
      assert %{weight_five_hour: ["must be a number"]} = errors(custom("abc", "1"))
      assert %{weight_five_hour: ["must be a number"]} = errors(custom("NaN", "1"))
    end

    test "needs both, each beside its own box" do
      changeset = change(%{"weight_plan" => "custom", "weight_five_hour" => "2"})
      assert %{weight_weekly: ["is required for a custom plan"]} = errors(changeset)

      changeset = change(%{"weight_plan" => "custom"})

      assert %{
               weight_five_hour: ["is required for a custom plan"],
               weight_weekly: ["is required for a custom plan"]
             } = errors(changeset)
    end
  end
end
