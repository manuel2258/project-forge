defmodule Forge.Proposals.Queued do
  @moduledoc """
  The mark of a proposal whose current wait began after ticket 127's release: it is a queue item
  while it is open and has one (`docs/design/ticket-proposals.md` § Where it surfaces). `since` is
  when the wait began and is part of the item's reference, so a reopen — a new wait — is a new item
  that pushes again, and the rewrite of a proposal nobody has decided leaves the row alone.
  """

  use Ecto.Schema

  @primary_key {:artifact_id, :binary_id, autogenerate: false}
  @foreign_key_type :binary_id
  schema "queued_proposals" do
    field :since, :utc_datetime
    belongs_to :project, Forge.Projects.Project
  end
end
