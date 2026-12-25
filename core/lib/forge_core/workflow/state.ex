defmodule ForgeCore.Workflow.State do
  @moduledoc """
  One state of a workflow. A job state has a `prompt` and runs one job per entry; a command
  state has `invoke` and runs the commands it names, mapping their exit statuses through `exit`
  (`docs/design/commands.md`); a human state has neither and waits for a transition taken by a
  person or the engine.

  `on_enter` names actions the platform takes when a ticket arrives in the state. `merge`:
  entering the state merges the changeset its transition named into the project's default branch.
  `update`: entering the state brings the ticket's branch up to date with the default branch and
  takes the state's one edge out, running no job (`docs/design/workflow-grammar-v1.md` § Bringing
  the branch up to date). `on_conflict`, on either state, names where a conflict sends the ticket
  instead (§ Merging).
  """

  alias ForgeCore.Workflow
  alias ForgeCore.Workflow.{Budget, Resources}

  @actions [:merge, :update]

  @enforce_keys [:name]
  defstruct [
    :name,
    :prompt,
    :env,
    :model,
    :effort,
    :harness,
    :budget,
    :outcomes,
    :resources,
    :os,
    :timeout_ms,
    :exit,
    :on_conflict,
    :opens,
    :on_return,
    :proposals,
    chat: false,
    inputs: [],
    produces: [],
    optional: [],
    on_enter: [],
    invoke: [],
    may_invoke: %{},
    secrets: []
  ]

  @typedoc "One entry of `invoke`: the command's name and the argument vector it is run with."
  @type invocation :: %{command: String.t(), args: [String.t()]}

  @typedoc "What `may_invoke` grants for one command. `concurrent` nil is no limit of its own."
  @type grant :: %{max: pos_integer(), concurrent: pos_integer() | nil}

  @type action :: :merge | :update

  @type t :: %__MODULE__{
          name: String.t(),
          prompt: String.t() | nil,
          env: String.t() | nil,
          # What this state's job runs on. Nil means the project's, then the machine's — see
          # `docs/design/workflow-grammar-v1.md` § Model for why it is per state and why its
          # value is not validated against a list.
          model: String.t() | nil,
          # How hard this state's job thinks. Nil means the project's, then the machine's — see
          # `docs/design/workflow-grammar-v1.md` § Effort for why it is a dial of its own and why
          # its value is not validated against a list.
          effort: String.t() | nil,
          # Which harness runs this state's job: `ForgeCore.Harness.names/0`. Nil means the
          # project's, then Claude Code (`docs/design/workflow-grammar-v1.md` § Harness).
          harness: String.t() | nil,
          budget: Budget.t() | nil,
          inputs: [String.t()],
          produces: [String.t()],
          # A job state's: which of its produced documents it may finish without writing, by
          # artifact name (`docs/design/workflow-grammar-v1.md` § Semantics).
          optional: [String.t()],
          outcomes: [String.t()] | nil,
          # What this state's job asks the scheduler for. Nil in either field means the
          # workflow's defaults, then the platform's — `ForgeCore.Workflow.resources/2` walks
          # the part of that chain this project can see.
          resources: Resources.t() | nil,
          # The operating system this state's job runs on. Nil means the workflow's `defaults`, then
          # Linux — `ForgeCore.Workflow.os/2` walks the chain (`docs/design/workflow-grammar-v1.md`
          # § Operating system).
          os: :linux | :windows | nil,
          # A job state's: how long one run may take, in milliseconds. Nil means the workflow's
          # `defaults`, then `ForgeCore.Workflow.default_timeout_ms/0` — `ForgeCore.Workflow.timeout_ms/2`
          # walks the chain (`docs/design/workflow-grammar-v1.md` § Timeout).
          timeout_ms: pos_integer() | nil,
          on_enter: [action()],
          # A merging or updating state's: where a conflict sends the ticket instead of refusing or
          # sticking.
          on_conflict: String.t() | nil,
          # A human state's: the page, by name and without its marker, that a person opens while
          # the ticket rests here (`docs/design/pages.md`). A state elsewhere produces it.
          opens: String.t() | nil,
          # A command state's: what it runs on entry, and the outcome each exit status selects —
          # keyed by the status, or `"*"` for any other.
          invoke: [invocation()],
          exit: %{(non_neg_integer() | String.t()) => String.t()} | nil,
          # A job state's: which commands its agent may run, and how many.
          may_invoke: %{String.t() => grant()},
          # A job state's: the project secrets its job is handed, by name
          # (`docs/design/secrets.md` § The workflow is the access list).
          secrets: [String.t()],
          # A job state's: whether entering it opens a conversation instead of running a job
          # (`docs/design/workflow-grammar-v1.md` § Chat steps).
          chat: boolean(),
          # A job state's: how a ticket's return to it starts (`ForgeCore.Workflow.Start`), nil when
          # not declared (`docs/design/workflow-grammar-v1.md` § How a return starts).
          on_return: ForgeCore.Workflow.Start.t() | nil,
          # A job state's, or a chat step's: how many ticket proposals one job of it — or one turn
          # of the conversation — may write, 0 to 5; nil means the platform's default
          # (`docs/design/ticket-proposals.md` § Any job, and its limit).
          proposals: 0..5 | nil
        }

  @doc "The entry actions v1 knows."
  @spec actions() :: [action()]
  def actions, do: @actions

  @spec merges?(t()) :: boolean()
  def merges?(%__MODULE__{on_enter: on_enter}), do: :merge in on_enter

  @doc """
  Whether entering the state brings the ticket's branch up to date and takes its one edge out
  (`docs/design/workflow-grammar-v1.md` § Bringing the branch up to date).
  """
  @spec updates?(t()) :: boolean()
  def updates?(%__MODULE__{on_enter: on_enter}), do: :update in on_enter

  @doc "Whether the state runs an agent: it has a prompt."
  @spec job?(t()) :: boolean()
  def job?(%__MODULE__{prompt: prompt}), do: prompt != nil

  @doc """
  Whether the state is a chat step: a job state whose entry opens a conversation a person ends,
  rather than a job that ends itself. False for every state that is not a job state — the
  validator refuses `chat` on the others, so the `job?` test is an equivalent mutant there.
  """
  @spec chat?(t()) :: boolean()
  def chat?(%__MODULE__{chat: chat} = state), do: chat == true and job?(state)

  @doc "Whether the state runs commands on entry and nothing else."
  @spec command?(t()) :: boolean()
  # `prompt: nil` is an equivalent mutant for any validated workflow, which refuses a state with
  # both a prompt and `invoke`; kept so the three shapes stay exclusive by definition.
  def command?(%__MODULE__{prompt: nil, invoke: [_ | _]}), do: true
  def command?(%__MODULE__{}), do: false

  @doc "Whether entering the state starts work — an agent or commands — that ends in an outcome."
  @spec runs?(t()) :: boolean()
  def runs?(state), do: job?(state) or command?(state)

  @doc """
  Whether the state waits for a person: it runs nothing and the platform does not move on from it
  by itself. An update step runs nothing either, and is not one.
  """
  @spec human?(t()) :: boolean()
  def human?(state), do: not runs?(state) and not updates?(state)

  @doc """
  The document whose front matter carries the job's outcome, or nil if none.

  `ForgeCore.Workflow.outcome_document/1`'s answer about this state's `produces`. Its one caller
  here asks only whether there is one, so the stripping is an equivalent mutant *at this call
  site* and is pinned where it is defined and where `ForgeCore.Job.Spec` reads it — the name the
  worker writes and the engine keys on comes from there.
  """
  @spec outcome_document(t()) :: String.t() | nil
  def outcome_document(%__MODULE__{produces: produces}), do: Workflow.outcome_document(produces)

  @doc "Whether this state may finish without writing `name`."
  @spec optional?(t(), String.t()) :: boolean()
  def optional?(%__MODULE__{optional: optional}, name), do: name in optional
end
