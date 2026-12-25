defmodule Forge.Tickets.Ticket do
  @moduledoc """
  A unit of work moving through its project's workflow. The workflow is pinned at admission:
  `workflow` holds the parsed definition and `workflow_commit` the commit it was read from.
  `ticket_type` is the type it was admitted as, which names the file a re-pin reads; nil is the
  single `.forge/workflow.yml` (`docs/design/ticket-types.md`).
  `state` is a state name from that definition; `status` is the engine's view of the ticket.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @open [:active, :stuck]

  @doc """
  The statuses of a ticket that still has work ahead of it: active, or stuck waiting for a person.
  Done and cancelled are not. The one definition every surface and guard reads, so "open" cannot
  mean one thing on the board and another in the engine.
  """
  @spec open_statuses() :: [atom()]
  def open_statuses, do: @open

  @doc "`open_statuses/0` as a guard."
  defguard open?(status) when status in @open

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "tickets" do
    field :number, :integer
    field :title, :string
    field :body, :string, default: ""
    field :base_commit, :string
    field :branch, :string
    field :workflow, :map
    field :workflow_commit, :string
    field :ticket_type, :string

    # Whether the ticket's jobs and chats may change its workflow, which only a person turns
    # (`docs/design/own-workflow.md`). Off for every ticket that never had it on.
    field :workflow_edits, :boolean, default: false

    # Where the pin was read from: the default branch (or what the platform reads the way admission
    # does) or the ticket's own branch. The merge guard follows this and not the switch.
    field :workflow_from, Ecto.Enum, values: [:default, :branch], default: :default

    # The names of the secrets the workflow of the last pin from the default branch hands out, kept
    # from the first pin read from the branch on and nil while the pin is the default branch's own.
    field :baseline_secrets, {:array, :string}

    field :state, :string
    field :status, Ecto.Enum, values: [:active, :stuck, :done, :cancelled], default: :active
    field :usage, :integer, default: 0
    field :usage_converted, :boolean, default: false

    # When it last became done or cancelled, kept by `progress_changeset/2` and cleared when it
    # opens again: the archive's clock (`docs/design/storage.md` § Retention and archiving).
    field :closed_at, :utc_datetime
    # The size of the blobs of its jobs and files, kept as they are written and deleted, never by
    # walking the store. Null: not counted yet, which only a row that predates the archive is; a
    # ticket made since starts at 0 (the column's default is too).
    field :blob_bytes, :integer, default: 0

    # What people have added to the workflow's `limits.ticket_tokens` for this ticket alone, on the
    # Extend and Run again forms: kept as an addition so a re-pin that moves the workflow's cap
    # moves it under the raise (`Forge.Spend.ticket_cap/2`, `Forge.Tickets.CapRaise`).
    field :cap_raise, :integer, default: 0

    # How many times the ticket's warm build was cleared. A command copy is usable only when the
    # epoch it was kept under is this one, so a clear stops every copy on every machine at once
    # (`docs/design/worker-tier.md` § The command copy).
    field :warm_epoch, :integer, default: 0
    field :pending_transition, :map

    # A hold: set while a person has put the ticket on hold. `held_transition` and `held_entry` are
    # what the engine would have done meanwhile and does at release (`docs/design/workflow-grammar-v1.md`
    # § Holding a ticket). A flag and not a status, so a held ticket keeps its place in the merge
    # queue and its finishing run's outcome is still recorded.
    field :held_at, :utc_datetime
    field :held_transition, :map
    field :held_entry, :map
    field :position, :integer, default: 0

    # How soon a person wants it started: high, normal or low (`docs/design/ui.md` § The backlog
    # page). It groups every priority order — ordering by `(priority, position)` is that order —
    # and does not touch which job gets a machine first.
    field :priority, Ecto.Enum, values: [high: 1, normal: 2, low: 3], default: :normal

    # The open take-over, while the ticket is being worked on outside forge: a hold with a name on
    # it (`docs/design/outside-work.md`). Always with `held_at`, which the database checks.
    belongs_to :takeover, Forge.Tickets.Takeover

    # Who holds the ticket, as a list names them (`Forge.Tickets.Doing.takers/1`): set by a read
    # that draws rows, never stored.
    field :holder, :string, virtual: true

    belongs_to :project, Forge.Projects.Project
    belongs_to :milestone, Forge.Milestones.Milestone
    has_many :jobs, Forge.Jobs.Job
    has_many :artifacts, Forge.Artifacts.Artifact
    has_many :events, Forge.Events.Event

    timestamps(type: :utc_datetime)
  end

  @type priority :: :high | :normal | :low

  @doc "Changeset for a person changing an open ticket's priority: it goes to `position`, the bottom of its list."
  def priority_changeset(ticket, priority, position),
    do: change(ticket, priority: priority, position: position)

  @doc "Changeset for admitting a ticket. Everything pinned is required up front."
  def admit_changeset(ticket, attrs) do
    ticket
    |> cast(attrs, [
      :project_id,
      :number,
      :title,
      :body,
      :base_commit,
      :branch,
      :workflow,
      :workflow_commit,
      :ticket_type,
      :state,
      :held_at,
      :held_entry,
      :milestone_id,
      :position,
      :priority,
      :workflow_edits
    ])
    |> validate_required([
      :project_id,
      :number,
      :title,
      :base_commit,
      :branch,
      :workflow,
      :workflow_commit,
      :state
    ])
    |> validate_number(:number, greater_than: 0)
    |> foreign_key_constraint(:project_id)
    |> unique_constraint([:project_id, :number])
  end

  @doc """
  Changeset for a person re-pinning the ticket's workflow (`Forge.Engine.repin/2`): the definition
  and the commit it was read at, together, and nothing else.
  """
  def repin_changeset(ticket, attrs) do
    ticket
    |> cast(attrs, [:workflow, :workflow_commit, :workflow_from, :baseline_secrets])
    |> validate_required([:workflow, :workflow_commit, :workflow_from])
    |> check_constraint(:baseline_secrets, name: :tickets_baseline_follows_branch_pin)
  end

  @doc """
  Changeset for a person turning the switch (`Forge.Tickets.set_workflow_edits/4`), and nothing
  else.
  """
  def workflow_edits_changeset(ticket, attrs) do
    ticket
    |> cast(attrs, [:workflow_edits])
    |> validate_required([:workflow_edits])
  end

  @doc """
  Changeset for a release taking its version as its title (`Forge.ReleaseTickets`) and for a
  person retitling a ticket (`Forge.Operator.retitle/3`, which refuses a release's), and nothing
  else.
  """
  def rename_changeset(ticket, attrs) do
    ticket
    |> cast(attrs, [:title])
    |> validate_required([:title])
  end

  @doc """
  Changeset for a release refreshing a ticket that never started (`Forge.Engine.release/2`): the
  pinned workflow, the commit it was read at and the base the branch moves to, together.
  """
  def refresh_changeset(ticket, attrs) do
    ticket
    |> cast(attrs, [:workflow, :workflow_commit, :base_commit])
    |> validate_required([:workflow, :workflow_commit, :base_commit])
    # Read from the default branch, as admission reads it: nothing it pins is the ticket's own.
    |> put_change(:workflow_from, :default)
    |> put_change(:baseline_secrets, nil)
  end

  @doc "Changeset for the hold: `held_at`, what waits on it, and nothing else."
  def hold_changeset(ticket, attrs) do
    cast(ticket, attrs, [:held_at, :held_transition, :held_entry])
  end

  @doc "Changeset for the hold a take-over is: `held_at`, what waits on it, the take-over, and nothing else."
  def takeover_changeset(ticket, attrs) do
    ticket
    |> cast(attrs, [:held_at, :held_transition, :held_entry, :takeover_id])
    |> foreign_key_constraint(:takeover_id)
    |> check_constraint(:takeover_id, name: :tickets_takeover_is_a_hold)
  end

  @doc "Whether the ticket is taken over: on hold with a person's or a token's name on it."
  @spec taken_over?(%__MODULE__{}) :: boolean()
  def taken_over?(%__MODULE__{takeover_id: nil}), do: false
  def taken_over?(%__MODULE__{}), do: true

  @doc "Changeset for a ticket's milestone and its place in that milestone's order, and nothing else."
  def place_changeset(ticket, attrs) do
    ticket
    |> cast(attrs, [:milestone_id, :position])
    |> validate_required([:position])
    |> foreign_key_constraint(:milestone_id)
  end

  @doc "Whether the ticket is on hold."
  @spec held?(%__MODULE__{}) :: boolean()
  def held?(%__MODULE__{held_at: nil}), do: false
  def held?(%__MODULE__{}), do: true

  @doc """
  Changeset for the base a ticket's changeset is diffed against moving on, after its branch merged
  the default branch (`docs/design/workflow-grammar-v1.md` § Merging), and nothing else.
  """
  def base_changeset(ticket, attrs) do
    ticket
    |> cast(attrs, [:base_commit])
    |> validate_required([:base_commit])
  end

  @doc """
  Changeset for the engine moving a ticket: state, status, accumulated usage, the cap raise a person
  made with an extension or a restart, and the approval or hold it waits on
  (`pending_transition`, `held_transition`, `held_entry`), and nothing else.
  """
  def progress_changeset(ticket, attrs) do
    ticket
    |> cast(attrs, [
      :state,
      :status,
      :usage,
      :cap_raise,
      :pending_transition,
      :held_transition,
      :held_entry
    ])
    |> validate_required([:state, :status, :usage])
    |> validate_number(:usage, greater_than_or_equal_to: 0)
    |> validate_number(:cap_raise, greater_than_or_equal_to: 0)
    |> put_closed_at(ticket)
  end

  # Done or cancelled starts the archive's clock; opening again stops it.
  defp put_closed_at(changeset, ticket) do
    case get_change(changeset, :status) do
      status when status in [:done, :cancelled] ->
        put_change(changeset, :closed_at, DateTime.utc_now(:second))

      status when status in @open ->
        if is_nil(ticket.closed_at), do: changeset, else: put_change(changeset, :closed_at, nil)

      nil ->
        changeset
    end
  end
end
