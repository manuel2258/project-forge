defmodule Forge.Tickets.Dependency do
  @moduledoc """
  A ticket that waits on another (`docs/design/workflow-grammar-v1.md` § Dependencies of a ticket's
  first start). The row says who depends on whom; the `ticket.dependency_added` event says who made
  it so. Both tickets are of one project and no chain of them is a cycle: `Forge.Tickets.Dependencies`
  checks both under the project's row lock, and the database refuses a ticket that depends on itself.
  """

  use Ecto.Schema

  @primary_key false
  @foreign_key_type :binary_id
  schema "ticket_dependencies" do
    belongs_to :ticket, Forge.Tickets.Ticket
    belongs_to :depends_on, Forge.Tickets.Ticket

    timestamps(type: :utc_datetime, updated_at: false)
  end
end
