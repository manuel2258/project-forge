defmodule Forge.Credentials.RulesetRule do
  @moduledoc """
  A rule's place in a ruleset. `user_id` is the owner of both, and the database's composite keys hold
  that it is (`docs/design/credentials.md` § Rules and rulesets).
  """

  use Ecto.Schema

  @primary_key false
  @foreign_key_type :binary_id
  schema "credential_ruleset_rules" do
    belongs_to :ruleset, Forge.Credentials.Ruleset, primary_key: true
    belongs_to :rule, Forge.Credentials.Rule, primary_key: true
    field :user_id, :binary_id
    field :position, :integer
  end

  @type t :: %__MODULE__{}
end
