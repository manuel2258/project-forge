defmodule Forge.Grants.Grant do
  @moduledoc """
  What a person lent one job or chat (`docs/design/tokens.md` § A job's access): a reach, areas and
  git access, **the granter's authority and never more**. The guard checks it on every use against
  the granter as they are now (`Forge.Tokens.Guard`), so it holds no copy of what the granter may do.

  `ended_at` null is *in force*; a job holds at most one (a unique index). The row is kept when it
  ends, as the record of who granted what.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "access_grants" do
    field :how, Ecto.Enum, values: [:as_asked, :changed, :unasked]
    field :reach, Ecto.Enum, values: [:project, :projects, :every_project]
    embeds_one :areas, Forge.Tokens.Areas, on_replace: :update

    field :git_access, Ecto.Enum,
      values: [:none, :reader, :branch, :developer, :admin],
      default: :none

    field :ended_at, :utc_datetime
    field :end_reason, Ecto.Enum, values: [:replaced, :withdrawn]

    belongs_to :job, Forge.Jobs.Job
    belongs_to :granter, Forge.Accounts.User
    belongs_to :request, Forge.Grants.Request
    belongs_to :git_ticket, Forge.Tickets.Ticket
    belongs_to :ended_by, Forge.Accounts.User
    has_many :grant_projects, Forge.Grants.GrantProject

    timestamps(type: :utc_datetime, updated_at: false)
  end
end
