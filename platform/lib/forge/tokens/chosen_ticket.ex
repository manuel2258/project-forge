defmodule Forge.Tokens.ChosenTicket do
  @moduledoc "A ticket a token with `tickets` reach names (`docs/design/tokens.md` § Reach)."

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "token_tickets" do
    belongs_to :token, Forge.Git.Token
    belongs_to :ticket, Forge.Tickets.Ticket
  end
end
