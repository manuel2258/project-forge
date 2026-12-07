defmodule Forge.Credentials.Ruleset do
  @moduledoc """
  A named, ordered list of a person's rules, which any number of their credentials may follow: the
  first rule that holds decides a credential's priority now.
  `docs/design/credentials.md` § Rules and rulesets.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "credential_rulesets" do
    belongs_to :user, Forge.Accounts.User
    field :name, :string

    timestamps(type: :utc_datetime)
  end

  @type t :: %__MODULE__{}
end
