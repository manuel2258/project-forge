defmodule Forge.Jobs.Run do
  @moduledoc """
  One start of a job: where it ran, on which credential, and what it used
  (`docs/design/credentials.md` § Spend).

  Written by `Forge.Jobs.Runs` and nowhere else. A run is opened in the transaction that marks its
  job running and closed when the job reports, stops, or is found to have lost its run.
  """

  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "job_runs" do
    belongs_to :job, Forge.Jobs.Job
    belongs_to :credential, Forge.Credentials.Credential
    belongs_to :worker, Forge.Workers.Worker
    # The extension whose figures this run was started on, nil for a run no extension reopened
    # (`docs/design/data-model.md`).
    belongs_to :extension, Forge.Jobs.Extension
    # Whether the run resumed its session, as the worker says: false where it was refused or could
    # not be restored, nil where nothing reported (`docs/design/claude-code-events.md` § Resume).
    field :resumed, :boolean
    field :started_at, :utc_datetime
    # Weighted tokens (`ForgeCore.Usage`), the tokens by kind behind them (nil where `converted`),
    # and Claude Code's own dollar figure, kept for information and read by no cap and no pick.
    field :usage, :integer, default: 0
    field :tokens, :map
    # What each named model used of `tokens`, by kind: a map of model name to tokens, nil where
    # nothing was kept per model (a run recorded before ticket 120 and not restated, or by an older
    # worker). What no name accounts for is not stored but derived (`ForgeCore.Usage.remainder/2`)
    # and is weighed at the common weights (`docs/design/capacity.md` § Usage in weighted tokens).
    field :models, :map
    field :claude_cost_usd, :decimal
    field :converted, :boolean, default: false
    # Copied from the credential's kind when the run opens: a live exclusive run is a hold on its
    # credential, and the database lets there be one (`Forge.Credentials` § Holding).
    field :exclusive, :boolean, default: false
    field :finished_at, :utc_datetime

    # What the run's context held when it ended, in tokens (the last main-thread model call's input
    # and cache), nil where the run made no call; and, for a run that compacted its session first,
    # the context before and after (`docs/design/workflow-grammar-v1.md` § How a return starts).
    # Kept only as non-negative whole numbers (`Forge.Jobs.Runs`).
    field :context_tokens, :integer
    field :compacted_before, :integer
    field :compacted_after, :integer

    timestamps(type: :utc_datetime)
  end
end
