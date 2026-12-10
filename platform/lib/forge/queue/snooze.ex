defmodule Forge.Queue.Snooze do
  @moduledoc """
  One person's snooze of one item of their queue (`docs/design/ui.md` § Snoozing,
  `docs/design/data-model.md` § Queue snoozes).

  `ref` is the reference `Forge.Queue` gives one wait, so what starts waiting later on the same
  ticket is a new item and is not snoozed. `until` is the moment it ends, or nil for *until I bring
  it back*. A row whose time has passed, or that was brought back (`until` set to then), is kept
  only for its `choice`, which is offered first the next time the item is snoozed.
  """

  use Ecto.Schema

  @choices [:hour, :four_hours, :evening, :tomorrow, :forever, :picked]

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "queue_snoozes" do
    field :ref, :string
    field :until, :utc_datetime
    field :choice, Ecto.Enum, values: @choices

    belongs_to :user, Forge.Accounts.User
    belongs_to :project, Forge.Projects.Project
    belongs_to :ticket, Forge.Tickets.Ticket

    timestamps(type: :utc_datetime)
  end

  @type t :: %__MODULE__{}

  @doc "The six choices, in the order the menu offers them."
  @spec choices() :: [atom()]
  def choices, do: @choices

  @doc "Whether the snooze is still on at `now`: no end, or an end after it."
  @spec active?(t(), DateTime.t()) :: boolean()
  def active?(%__MODULE__{until: nil}, _now), do: true
  def active?(%__MODULE__{until: until}, now), do: DateTime.compare(until, now) == :gt
end
