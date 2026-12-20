defmodule Forge.Jobs.Job do
  @moduledoc """
  One execution of one job state. `spec` is written once and never changed: prompt, input
  manifest pinned by artifact version, environment, commit, budgets and permitted children.
  A job has a process only while `status` is `:running`.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias ForgeCore.Workflow.Resources

  # `:parked` is a job waiting on commands it invoked: it holds no slice, unlike `:waiting`, and
  # is live for its ticket (`docs/design/commands.md` § Always park).
  @statuses [:pending, :running, :waiting, :parked, :hibernated, :finished]
  @outcomes [:converged, :did_not_converge, :budget_exhausted, :error, :cancelled]
  # Which ceiling a `budget_exhausted` job ran out of. Not an outcome of its own: the engine
  # routes on the outcome, and a workflow naming `budget_exhausted` must keep working whichever
  # ceiling bound (`docs/design/capacity.md` § Four exhaustions, three treatments).
  @ceilings [:turns, :tokens, :timeout]
  @kinds [:workflow, :chat, :command]

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "jobs" do
    field :kind, Ecto.Enum, values: @kinds, default: :workflow
    # A conversation's model, chosen when it was opened. A workflow job has none: its model is
    # its state's, which is in the pinned workflow rather than on the row.
    field :model, :string
    # A conversation's effort, chosen with its model and fixed the same way. A workflow job has
    # none, for the same reason: its effort is its state's.
    field :effort, :string
    # Which harness runs it, fixed when the job is made: its state's, else its project's, else
    # Claude Code (`Forge.Jobs.resolve_harness/2`). Nil for a command, which runs none.
    field :harness, :string
    field :state, :string
    field :attempt, :integer
    field :spec, :map
    # What the scheduler gates on, resolved once at creation from the workflow's chain and the
    # platform's defaults (`docs/design/provisioning.md` § What a job asks for). Denormalised out
    # of `spec` because `Workers.promised/1` sums them across a worker's jobs on every pass, and
    # written once like `spec` for the same reason: what a job was admitted as does not change
    # under it. Nullable in the database for rows that predate the column; required here, because
    # a job with no figures is one the gate cannot place.
    field :memory_max, :integer
    field :cores, :integer
    # The operating system it needs, fixed with its figures from the ticket's pinned workflow
    # (`ForgeCore.Workflow.os/2`, `docs/design/provisioning.md` § What a job asks for). A chat a
    # person opens is always Linux; the database says Linux for every row that predates it.
    field :os, Ecto.Enum, values: [:linux, :windows], default: :linux
    # The project secrets it is handed, by name: its state's, its command's, or what the person
    # opening a conversation picked. Written once, like `spec` (`docs/design/secrets.md`).
    field :secret_names, {:array, :string}, default: []
    field :status, Ecto.Enum, values: @statuses, default: :pending
    field :outcome, Ecto.Enum, values: @outcomes
    field :declared_outcome, :string
    # What a `budget_exhausted` job ran out of: its turn ceiling, its token ceiling, or the
    # run's `timeout`. Null for every other job — and for one recorded before the column
    # existed, or by a worker too old to send it, where nothing on the row can say.
    field :exhausted, Ecto.Enum, values: @ceilings
    # A command's exit status; nil for every other kind, and for a command that ended without one.
    field :exit_status, :integer
    field :turns, :integer, default: 0
    field :usage, :integer, default: 0
    field :usage_converted, :boolean, default: false
    field :harness_session_id, :string
    # The latest session file the worker uploaded — `%{"key", "version"}` — which a resume on
    # another machine puts back (`docs/design/claude-code-events.md` § Resume).
    field :session_blob, :map
    # Whether the store holds no session snapshot but the one `session_blob` names. False from the
    # moment a new one is recorded until `Forge.Archiving.Sessions.prune/1` has deleted the rest, and
    # for every row that predates it until a daily run has looked (`docs/design/storage.md`
    # § Retention and archiving).
    field :sessions_pruned, :boolean, default: true
    # The size of the blobs this job holds, kept as they are written and deleted; used only for a
    # project chat, whose blobs no ticket counts. Null: not counted yet, which only a row that
    # predates the archive is; a job made since starts at 0.
    field :blob_bytes, :integer, default: 0
    field :started_at, :utc_datetime
    field :finished_at, :utc_datetime

    # A command's warm build (`docs/design/worker-tier.md` § The command copy): the ticket's epoch
    # when it was assigned, where its tree came from, whether its build was kept and why not, and
    # the kept copy's size. Null for any other job and for a command a worker did not report on.
    field :warm_epoch, :integer
    field :warm_source, :string
    field :warm_kept, :boolean
    field :warm_unkept, :string
    field :warm_size, :integer
    # The sizes of a kept copy's ignored folders (`ForgeCore.WarmBuild.folders/1`), or nil.
    field :warm_folders, :map

    # The command that left the copy this one started from.
    belongs_to :warm_from, __MODULE__

    belongs_to :ticket, Forge.Tickets.Ticket
    # A workflow job reaches its project through its ticket, but a project chat has no ticket;
    # without this there is nothing to clone and no project to schedule it for.
    belongs_to :project, Forge.Projects.Project
    belongs_to :parent_job, __MODULE__
    # The previous attempt of this state whose session this one forks: a new attempt the ticket
    # came back to (`docs/design/claude-code-events.md` § Resume). Cleared when a resume is refused.
    belongs_to :resume_from, __MODULE__

    # How the attempt began (`docs/design/workflow-grammar-v1.md` § How a return starts): the way
    # (`fresh`, `resume` or `compact`), who chose it (`start_by`), why the rule said so
    # (`start_reason`), the size of the previous attempt's context it read (`start_size`, tokens)
    # and the limit it was set against (`start_limit`, where a size decided), and the person or
    # token behind a choice a person made. Written once with the job; null on a
    # job made before the columns, which means *not recorded*, and on a command's and a chat's.
    field :start, Ecto.Enum, values: [:fresh, :resume, :compact]

    field :start_by, Ecto.Enum,
      values: [:first, :transition, :state, :defaults, :auto, :person, :engine]

    field :start_reason, Ecto.Enum,
      values: [:below, :at_or_above, :no_size, :ended, :nothing_to_carry, :instructions_changed]

    field :start_size, :integer
    field :start_limit, :integer
    belongs_to :start_user, Forge.Accounts.User
    belongs_to :start_token, Forge.Git.Token
    belongs_to :start_via_token, Forge.Git.Token

    # The person's *Run again* that made this job, or released it from hold, so an attempt a person
    # restarted is told from one a transition sent back (`docs/design/archive.md` § The ledger).
    belongs_to :restart, Forge.Tickets.Restart
    belongs_to :worker, Forge.Workers.Worker
    # What pays for it: the credential it picked from its project's pool at its first start, and
    # keeps while that is usable (`docs/design/credentials.md` § How a job picks). A credential's
    # spend is a query over the jobs carrying it. Null for a job that has never started, and for
    # every job before credentials existed, which the node's own key paid for.
    belongs_to :credential, Forge.Credentials.Credential
    has_many :events, Forge.Events.Event

    # Sub-second, because the order jobs are read back in is the ticket's timeline and two jobs
    # of one ticket can be created within the same second.
    timestamps(type: :utc_datetime_usec)
  end

  @doc """
  The ceiling as the platform records it, from the word the worker reports it in.

  The wire keeps its old word, `wall_clock`: a worker already running reports a run its clock
  stopped as `killed`/`exhausted: :wall_clock`, and the spec it reads says `wall_clock` too, so
  that no worker protocol is bumped for a rename. Everything the platform records and shows says
  `timeout`, and this and `to_wire/1` are the only two places the words meet.
  """
  @spec from_wire(atom() | nil) :: atom() | nil
  def from_wire(:wall_clock), do: :timeout
  def from_wire(other), do: other

  @doc "The ceiling in the word the worker's side of the wire understands: `from_wire/1` reversed."
  @spec to_wire(atom() | nil) :: atom() | nil
  def to_wire(:timeout), do: :wall_clock
  def to_wire(other), do: other

  def statuses, do: @statuses
  def outcomes, do: @outcomes
  def kinds, do: @kinds

  @doc """
  Whether this is the conversation of a workflow step (`docs/design/conversations.md` § A
  conversation that is a step): a chat that names a state. `attempt` is its visit.
  """
  def step?(%__MODULE__{kind: :chat, state: state}), do: state != nil
  def step?(%__MODULE__{}), do: false

  @doc """
  Changeset for creating a job. The spec is immutable from here on.

  What is required depends on the kind, and the database says the same thing in a CHECK
  constraint: a workflow job has a ticket, a state and a spec; a chat has a project and none of
  them. Two statements of one rule, because a changeset can be bypassed and a constraint cannot.
  """
  def create_changeset(job, attrs) do
    job
    |> cast(attrs, [
      :kind,
      :ticket_id,
      :project_id,
      :state,
      :attempt,
      :parent_job_id,
      :resume_from_id,
      :restart_id,
      :start,
      :start_by,
      :start_reason,
      :start_size,
      :start_limit,
      :start_user_id,
      :start_token_id,
      :start_via_token_id,
      :spec,
      :worker_id,
      :model,
      :effort,
      :harness,
      :memory_max,
      :cores,
      :os,
      :secret_names
    ])
    |> validate_required([:kind, :project_id, :attempt, :memory_max, :cores])
    |> validate_shape()
    |> validate_number(:attempt, greater_than: 0)
    # The least a job can run in, and the last refusal on the platform's side: a caller that
    # bypassed the form and the grammar — the CLI, a future API — still cannot make a row with a
    # ceiling that takes its machine down (`docs/design/workflow-grammar-v1.md` § Resources).
    |> validate_number(:memory_max,
      greater_than_or_equal_to: Resources.minimum_memory(),
      message: Resources.too_little_memory()
    )
    |> validate_number(:cores, greater_than: 0)
    |> foreign_key_constraint(:ticket_id)
    |> foreign_key_constraint(:project_id)
    |> foreign_key_constraint(:parent_job_id)
    |> foreign_key_constraint(:worker_id)
    |> unique_constraint([:ticket_id, :state, :attempt])
    |> check_constraint(:kind, name: :jobs_kind_shape)
    |> check_constraint(:os, name: :jobs_os_known)
  end

  defp validate_shape(changeset) do
    case get_field(changeset, :kind) do
      :chat -> changeset |> validate_absent([:spec]) |> validate_step()
      _workflow_or_command -> validate_required(changeset, [:ticket_id, :state, :spec])
    end
  end

  # A chat step names its state and so needs the ticket it is a step of; a project chat has none.
  defp validate_step(changeset) do
    if get_field(changeset, :state) != nil and get_field(changeset, :ticket_id) == nil,
      do: add_error(changeset, :state, "a conversation is a step only of a ticket"),
      else: changeset
  end

  # A chat with a spec would be a chat the engine can read a budget and an outcome list out of.
  # (Its `state` is allowed: a step's conversation names the step, and says so on its row.)
  defp validate_absent(changeset, fields) do
    Enum.reduce(fields, changeset, fn field, changeset ->
      case get_field(changeset, field) do
        nil -> changeset
        _value -> add_error(changeset, field, "belongs to a workflow job, not a conversation")
      end
    end)
  end

  @doc "Changeset for everything that may change after creation. Never touches the spec."
  def progress_changeset(job, attrs) do
    job
    |> cast(attrs, [
      :status,
      :outcome,
      :declared_outcome,
      :exhausted,
      :turns,
      :usage,
      :harness_session_id,
      :session_blob,
      :resume_from_id,
      :worker_id,
      :credential_id,
      :started_at,
      :finished_at,
      :exit_status,
      :warm_epoch,
      :warm_source,
      :warm_from_id,
      :warm_kept,
      :warm_unkept,
      :warm_size,
      :warm_folders
    ])
    |> validate_required([:status])
    |> validate_number(:turns, greater_than_or_equal_to: 0)
    |> validate_number(:usage, greater_than_or_equal_to: 0)
    |> validate_outcome_only_when_finished()
    |> validate_ceiling_only_when_exhausted()
    |> unpruned_when_session_recorded()
  end

  # A newer session snapshot is in the store beside the older ones, which only the daily run or the
  # prune that follows the commit deletes: until then the row says so.
  defp unpruned_when_session_recorded(changeset) do
    if get_change(changeset, :session_blob),
      do: put_change(changeset, :sessions_pruned, false),
      else: changeset
  end

  # A ceiling is what `budget_exhausted` ran out of, so a job with any other outcome carrying one
  # would be a row saying it ran out of something it never ran out of. The other direction is not
  # required: a worker built before the ceiling crossed the wire reports none, and refusing its
  # result would lose the whole run over a word.
  #
  # **Refusing is not free either**, and the comment above used to imply it was: an error here
  # fails `Forge.Jobs.complete/2`, and the worker forgets the message on any answer, `not_recorded`
  # included (`ForgeWorker.Link.handle_reply/3`) — it is *not* re-sent. A refused
  # result is therefore ended by the channel as an error, with the refused fields as the reason
  # (`Forge.Jobs.abandon/5`), rather than left `running`. No worker built from this `forge_core`
  # can send that pair — every clause of `ForgeCore.Job.Outcome.finished/2` that names a ceiling
  # returns `:budget_exhausted` — so the only window is a worker from a revision where that stopped
  # being true, and the protocol is deliberately not bumped for an addition. Kept as a refusal rather
  # than a silent drop because the pair means one of the two facts is wrong, and guessing which would
  # be the worse answer.
  defp validate_ceiling_only_when_exhausted(changeset) do
    case {get_field(changeset, :outcome), get_field(changeset, :exhausted)} do
      {outcome, ceiling} when outcome != :budget_exhausted and ceiling != nil ->
        add_error(changeset, :exhausted, "only a budget_exhausted job ran out of a ceiling")

      _ok ->
        changeset
    end
  end

  # A conversation is over when a person is done with it, and that is not an outcome: there is no
  # state it left and no transition it selects. "Finished" means over; "outcome" is a workflow
  # word, and a chat carrying one would be a chat the engine could act on.
  defp validate_outcome_only_when_finished(%{data: %{kind: :chat}} = changeset) do
    case get_field(changeset, :outcome) do
      nil -> changeset
      _outcome -> add_error(changeset, :outcome, "a conversation has no outcome")
    end
  end

  defp validate_outcome_only_when_finished(changeset) do
    case {get_field(changeset, :status), get_field(changeset, :outcome)} do
      {:finished, nil} ->
        add_error(changeset, :outcome, "is required once finished")

      {status, outcome} when status != :finished and outcome != nil ->
        add_error(changeset, :outcome, "only a finished job has an outcome")

      _ ->
        changeset
    end
  end
end
