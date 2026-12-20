defmodule ForgeCore.Workflow.Defaults do
  @moduledoc """
  Workflow-wide fallbacks for keys a state may also declare: `resources`, `os`, and `timeout` and
  `on_return` for an agent state's runs.

  It is a struct rather than a bare `Resources` because the YAML key is `defaults:` with `resources:`
  nested under it, and the grammar has room for more: reading `workflow.defaults.resources` stays
  true when another default arrives, where a field called `default_resources` would have to be
  joined by a sibling.
  """

  alias ForgeCore.Workflow.Resources

  @enforce_keys []
  defstruct [:resources, :os, :timeout_ms, :on_return]

  @type t :: %__MODULE__{
          resources: Resources.t() | nil,
          os: :linux | :windows | nil,
          timeout_ms: pos_integer() | nil,
          on_return: ForgeCore.Workflow.Start.t() | nil
        }
end
