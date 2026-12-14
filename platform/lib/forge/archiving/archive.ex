defmodule Forge.Archiving.Archive do
  @moduledoc """
  What archiving one ticket, or one ended project chat, left behind: where its pack is, how many
  files were packed, removed and kept and their bytes, and whether it is unpacked (`state`) and until
  when. Exactly one of `ticket_id` and `job_id` (the chat) is set, the database checks it. One row
  for the subject's life: a second archiving updates it (`generation`), it is never deleted.

  `settled` is false from the moment a pack is recorded, or an unpack begins, until the raw bytes
  that no longer belong in the store have been deleted: whatever crashes in between leaves it false,
  and the next run finishes (`docs/design/storage.md` § Retention and archiving).
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "archives" do
    field :generation, :integer, default: 1
    field :pack_key, :string
    field :old_pack_key, :string
    field :pack_bytes, :integer, default: 0
    field :packed_count, :integer, default: 0
    field :packed_bytes, :integer, default: 0
    field :removed_count, :integer, default: 0
    field :removed_bytes, :integer, default: 0
    field :kept_count, :integer, default: 0
    field :kept_bytes, :integer, default: 0
    field :restored_bytes, :integer, default: 0
    field :archived_at, :utc_datetime
    field :state, Ecto.Enum, values: [:packed, :unpacked], default: :packed
    field :settled, :boolean, default: true
    field :repack, :boolean, default: false
    field :unpacked_until, :utc_datetime
    field :unpacked_at, :utc_datetime
    field :unpacked_by, :map

    belongs_to :ticket, Forge.Tickets.Ticket
    belongs_to :job, Forge.Jobs.Job
    belongs_to :project, Forge.Projects.Project
    has_many :entries, Forge.Archiving.Entry

    timestamps(type: :utc_datetime)
  end

  @type t :: %__MODULE__{}
end
