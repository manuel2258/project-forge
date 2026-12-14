defmodule Forge.Archiving.Entry do
  @moduledoc """
  One blob the archive took out of the store: `packed` (its bytes are a member of the archive's pack
  and come back on an unpack) or `removed` (gone for good). The key is the store's, which is what a
  read that misses asks about (`Forge.Archiving.gone/1`); `inserted_at` is the day it went. The row
  of the artifact version, attachment or page file that names the key stays as it was
  (`docs/design/storage.md` § Retention and archiving).
  """

  use Ecto.Schema

  @primary_key {:key, :string, autogenerate: false}
  @foreign_key_type :binary_id
  schema "archive_entries" do
    field :state, Ecto.Enum, values: [:packed, :removed]
    field :size, :integer
    field :content_hash, :string

    belongs_to :archive, Forge.Archiving.Archive

    timestamps(type: :utc_datetime, updated_at: false)
  end

  @type t :: %__MODULE__{}
end
