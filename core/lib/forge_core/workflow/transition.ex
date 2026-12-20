defmodule ForgeCore.Workflow.Transition do
  @moduledoc "An edge between two states, taken on an outcome, possibly requiring approval."

  alias ForgeCore.Workflow

  @enforce_keys [:from, :to]
  defstruct [:from, :to, :when, :max, :start, approve: [], queue: false]

  @type t :: %__MODULE__{
          from: String.t(),
          to: String.t(),
          when: String.t() | nil,
          max: pos_integer() | nil,
          approve: [String.t()],
          queue: boolean(),
          # How taking this edge into an agent state starts the new attempt, nil when not declared
          # (`docs/design/workflow-grammar-v1.md` § How a return starts).
          start: ForgeCore.Workflow.Start.t() | nil
        }

  @typedoc "Identifies a transition within a workflow, for counting how often it fired."
  @type id :: {String.t(), String.t(), String.t()}

  @doc "The `{from, to, outcome}` triple that identifies this transition."
  @spec id(t()) :: id()
  def id(%__MODULE__{from: from, to: to} = transition), do: {from, to, outcome(transition)}

  @doc "The outcome this transition matches: `when`, or the default when absent."
  @spec outcome(t()) :: String.t()
  def outcome(%__MODULE__{when: nil}), do: Workflow.default_outcome()
  def outcome(%__MODULE__{when: outcome}), do: outcome

  @spec requires_approval?(t()) :: boolean()
  def requires_approval?(%__MODULE__{approve: approve}), do: approve != []

  @doc """
  Whether taking this edge into a merging state queues the ticket instead of merging it
  (`docs/design/workflow-grammar-v1.md` § The merge queue). Always, wherever it is declared.
  """
  @spec queues?(t()) :: boolean()
  def queues?(%__MODULE__{queue: queue}), do: queue == true
end
