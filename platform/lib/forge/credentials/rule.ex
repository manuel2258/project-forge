defmodule Forge.Credentials.Rule do
  @moduledoc """
  A named rule of a person's about when one of their credentials is preferred: one condition and an
  effect, a priority from 0 to 99 (lower is tried first) or *off*.
  `docs/design/credentials.md` § Rules and rulesets.

  The condition is a map with a `"kind"`, built and read by `Forge.Credentials.Condition`; this
  schema stores whatever that module made, and the database checks the kind and the effect.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "credential_rules" do
    belongs_to :user, Forge.Accounts.User
    field :name, :string
    field :condition, :map
    field :off, :boolean, default: false
    field :priority, :integer

    timestamps(type: :utc_datetime)
  end

  @type t :: %__MODULE__{}
end
