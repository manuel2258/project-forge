defmodule Forge.Grants.Request do
  @moduledoc """
  What a job asked for beyond reading its own project (`docs/design/tokens.md` § A job's access).

  **Everything here is as the agent wrote it.** `projects` and `tickets` are names that were never
  resolved for the job, so a request reveals nothing about a project the job could not see; it is
  resolved only against the person who is deciding, and shown as text. `areas` is a map of area
  name to level. A job has at most one open request.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "access_requests" do
    field :reason, :string
    field :reach, Ecto.Enum, values: [:project, :projects, :tickets, :every_project]
    field :projects, {:array, :string}, default: []
    field :tickets, {:array, :string}, default: []
    field :areas, :map, default: %{}

    field :git_access, Ecto.Enum,
      values: [:none, :reader, :branch, :developer, :admin],
      default: :none

    field :git_ticket, :string
    field :status, Ecto.Enum, values: [:open, :granted, :refused, :replaced], default: :open
    field :decided_at, :utc_datetime
    field :comment, :string

    belongs_to :job, Forge.Jobs.Job
    # The run told how this was decided (`Forge.Grants.mark_told/1`), nil until one is.
    belongs_to :told_run, Forge.Jobs.Run
    belongs_to :decided_by, Forge.Accounts.User

    timestamps(type: :utc_datetime, updated_at: false)
  end
end
