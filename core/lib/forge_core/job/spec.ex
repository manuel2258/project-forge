defmodule ForgeCore.Job.Spec do
  @moduledoc """
  The immutable specification a job receives. Built by the platform at job creation, stored
  on the job row, sent to the worker, and never changed. See `docs/design/data-model.md`.

  Documents are inlined as `inputs[].content` so the worker needs no further round trip.
  `answered_keys` lists question keys a person has already answered on this ticket; a
  blocking question with one of these keys does not stop the job again. It is filled at
  run time, not stored.

  `pages` is the same kind of field: the ticket's pages (a project chat's, its own) as they stand
  when the run starts, filled at assignment and never stored, each a string-keyed map —
  `"name"`, `"version"` (the latest page version, an integer), `"files"` (file name to
  `%{"hash" => sha256 hex, "size" => bytes}`, which is what lets a worker skip uploading a file
  that has not changed), `"keys"` (how many keys the store holds), `"read_only"` (nil while it is
  writable, otherwise the reason: `"done"`, `"cancelled"` or `"ended"`), `"by"` (who wrote the
  latest version, in words) and `"at"` (when, ISO 8601). A page declared but not yet published has
  no entry. Nil for a command and for a run built before pages existed; the store itself is
  reached live through `$FORGE_PAGES_URL` and is never in a spec (`docs/design/pages.md`).
  """

  alias ForgeCore.Job.Spec.Input
  alias ForgeCore.Workflow

  # A conversation has no outcomes and no budget of its own (and no state, but a chat step's), so the keys a workflow
  # job must have cannot be enforced by the struct any more. They are enforced by `validate/1`
  # instead, at the one place a workflow spec is built — which is a weaker guarantee than the
  # compiler's and is why it is called rather than merely available.
  #
  # The alternative was a second struct, and it was rejected because a union type would then have
  # to be threaded through `Dir.prepare/3`, `Dir.collect/2`, `Prompt.compose/2`, `Slice.prepare/1`
  # and the whole wire format, to distinguish two things that are the same job everywhere else.
  @enforce_keys [:job_id, :branch]
  # `effort` is this struct's 32nd field, and at 32 the BEAM stores a struct as a hashmap rather
  # than a flatmap — which is what `Credo.Check.Warning.StructFieldAmount` is about. Suppressed
  # here and nowhere else: one of these exists per running job, so the cost is bytes, and the
  # alternative is folding `model` and `effort` into a nested harness field — a change to the
  # wire format and to every site that reads either, which is a ticket of its own rather than a
  # thing to do on the way past. Raising the check's limit for the whole project would hide the
  # next struct to cross the line, which is the one that might deserve the warning.
  # credo:disable-for-next-line Credo.Check.Warning.StructFieldAmount
  defstruct [
    :job_id,
    :ticket,
    :state,
    :attempt,
    :prompt,
    :prompt_path,
    :env,
    # What this job runs on, already resolved: the state's model, else the project's, else nil
    # for whatever the machine was built with. The worker does not re-decide it — the platform
    # knows the state and the project, and the machine knows neither.
    :model,
    # How hard this job thinks, already resolved the same way `model` is: the state's effort, else
    # the project's, else nil for whatever the machine was built with. The worker does not
    # re-decide it either.
    :effort,
    :commit,
    :branch,
    :budget,
    :preamble_hash,
    # What a reopened conversation had already said, rendered, for the new process to read as
    # `$FORGE_JOB/conversation.md`. Nil for a conversation's first process and for every workflow
    # job. Inlined like an input's content, and for the same reason: the worker needs no further
    # round trip (`docs/design/conversations.md` § Lifetime).
    :replay,
    # How the ticket came into this job's state: `%{"from", "outcome", "by", "comment"}`, from the
    # transition that created the job, or nil for the ticket's first state
    # (`docs/design/job-prompt.md` § How the job arrived). `"batch"` too when it came from a
    # command state: the batch of commands that state last ran to a decision.
    :entered,
    # A command job's whole description, string keys: `name`, `args`, `run`, `script` (the text of
    # `run` at the pinned commit, or `script_base64`, its bytes in base64, where they are not
    # UTF-8, as an `.exe`'s are, and JSON could not carry them: one of the two), `at` (the commit
    # to run against), `timeout_ms`, `produces`, `batch`, `keep_build` and `warm_start`, and
    # `concurrent` when its invoker's grant limits it (`docs/design/commands.md`).
    :command,
    kind: :workflow,
    inputs: [],
    # Optional inputs that had not been written when the job was created, by name. Named so the
    # manifest can say so rather than leave the agent to guess whether a missing file is a failure
    # (`docs/design/workflow-grammar-v1.md` § Inputs).
    absent_inputs: [],
    produces: [],
    # Which of `produces`'s documents this job may finish without writing, by artifact name
    # (`docs/design/workflow-grammar-v1.md` § Semantics). Everything else is a contract.
    optional: [],
    outcomes: ["done"],
    permitted_children: [],
    answered_keys: [],
    # What this job's agent may invoke, by command: `%{"max", "concurrent"}` from the state, and
    # `"remaining"` added at run time (`docs/design/workflow-grammar-v1.md` § Commands).
    may_invoke: %{},
    # The batch a parked job invoked, filled at run time for its resume: each entry's `command`,
    # `args`, `at`, `exit_status`, `outcome`, `duration_ms`, `log` (the file name under
    # `$FORGE_JOB/commands/`) or `refused` (`docs/design/job-prompt.md` § Commands).
    command_results: [],
    # The batch `entered` names, filled at run time the same way, each entry's `log` named
    # `entered-<n>-<command>.log`: what the commands of the state that sent the ticket here said
    # (`docs/design/job-prompt.md` § How the job arrived).
    entered_commands: [],
    # The commit the previous attempt of this state read as its `changeset`, filled at run time
    # for a job that reads one too: what a second review asks first is what changed since the
    # first (`docs/design/job-prompt.md` § How the job arrived).
    previous_changeset: nil,
    # The commit the ticket's change is measured from: `git diff <base>..HEAD` is the ticket's own
    # work whether or not its branch has taken the default branch in. Nil for a job with no ticket
    # and for a spec made before the key existed, whose manifest then says nothing
    # (`docs/design/job-prompt.md` § The ticket's base).
    base: nil,
    # The work people did on this ticket outside forge, filled at assignment: every take-over of
    # the ticket that was handed back, oldest first, string keys —
    # who took it, from when to when, who handed it back, the states, the commits and the note —
    # for the manifest's *Worked on outside forge*. Empty for a ticket nobody took over, and for
    # a spec made before the key existed, whose manifest then says nothing.
    outside: [],
    # An integrating job's (`docs/design/job-prompt.md` § Integrating the default branch), string
    # keys: `default_branch` when it is made, and at run time `head`, `base`, `paths`,
    # `changeset`, `cause` (`"update"` when an update step's conflict sent the job, else nil), `merges`
    # (each `sha` and `subject`, newest first) and `more`, for the manifest.
    # Nil for every other job.
    integration: nil,
    # What a person gave this job when they extended it after it ran out of budget, string keys:
    # `number` (which extension this is), `tokens`, `turns` (nil where the harness does not bound
    # them), `note`, `exhausted` (which ceiling ran out: "turns", "tokens", "wall_clock" or nil;
    # `"wall_clock"` is the wire's word for the time limit, which the platform records as `timeout`),
    # `used_tokens`, `used_turns` and `runs`, what the job had used before this run, and `later_run`,
    # true when an earlier run has already been given this extension (the run is a resume after a
    # question, a park or a limit): its budget is still the extension's, but a resumed run is not
    # told again that it ran out and was extended. A cold run has no memory, so it is told whatever
    # `later_run` says. Filled at run
    # time from the extension's record and never stored in the spec — the job's own budget is
    # never rewritten (`docs/design/capacity.md`). The worker composes the prompt's opening from
    # it, which is why a worker has to speak protocol 12 to be given one. Nil for every job no
    # person extended.
    extension: nil,
    # How a new attempt that carries a previous attempt's session on began, string keys, filled at
    # run time for the run that opens it and never stored in the spec: `way` (`"resume"` or
    # `"compact"`), `previous_attempt` (its number), `previous_ended` (the outcome it ended in, or nil
    # when it ended in none) and `instructions_changed` (true when a person carried the session
    # across a prompt or preamble that moved) and `size` (the context the platform recorded for
    # that session, or nil: what a compaction's report says it started from when the harness gives
    # none). The worker composes the opening from it, and compacts
    # when `way` says so (`docs/design/workflow-grammar-v1.md` § How a return starts). Nil for every
    # attempt that starts fresh, and for a run that resumes inside its job.
    start: nil,
    # The names of the project secrets this run holds in its environment, filled at assignment —
    # never a value, which travels sealed beside the spec (`docs/design/secrets.md` § Delivery).
    # What the manifest names, so the agent knows they are there and what not to do with them.
    secrets: [],
    # A conversation's: what it was opened with that has been deleted since, so a reopened one is
    # told the variable is gone rather than finding it missing (`docs/design/secrets.md`
    # § Conversations). Always empty for a workflow job, which does not run without them.
    secrets_gone: [],
    # A ticket conversation's, string keys: `transitions`, the targets a declared edge out of the
    # ticket's state reaches, each `%{"to", "approve"}`; `jumps`, every other state of the pinned
    # workflow, each `%{"to", "merges", "missing"}` — the inputs its job would still lack
    # (`docs/design/conversations.md` § Taking a transition); `pending`, the ticket's pending decision as the engine built it, `%{"from", "to",
    # "outcome", "approve"}`, or nil; `job_live`, whether a job of the
    # state was live when this started, since a transition is refused while one is; and
    # `workflow_broken`, whether the ticket's pinned workflow still parses — when it does not
    # there are no transitions to offer and the reason is worth saying
    # (`docs/design/conversations.md` § Taking a transition). Filled at run time, as `may_invoke`
    # is, and a snapshot of when the process started like the rest of a conversation's context.
    #
    # One field rather than three because they are one question — what can this chat do to its
    # ticket now — and are read in one place, the manifest's § Moving the ticket. Nil for a
    # project chat, for a chat step's (the person ends it, so there is nothing to ask for) and for
    # every workflow job, none of which reads it.
    moving: nil,
    # The files people attached on this ticket (or, for a project chat, to it), as the pool stands
    # when this run starts, string keys: `files`, each `%{"file", "name", "version", "size", "to",
    # "by", "at", "original"}` — `file` being the name in `$FORGE_JOB/attachments/`, `to` what it was
    # attached to in words — and `not_received`, each `%{"original", "to", "by", "at"}`, a file whose
    # upload failed that the words it came with still reach the agent. Filled at run time and never
    # stored; the keys and tokens to fetch them travel beside the spec, in the assignment
    # (`docs/design/attachments.md` § Delivery). Nil for a command, and for a run on a platform
    # before this existed. The worker composes the manifest's § Attached files from it, which is why
    # a worker has to speak protocol 13 to be given a job.
    attachments: nil,
    # The pages a run may read and write the store of, as they stand when it starts: see the
    # moduledoc for the shape. Filled at run time and never stored. The worker reads it to skip a
    # page file whose hash it already holds and to tell the agent which pages exist, which is why a
    # worker has to speak protocol 16 to be given one (`docs/design/pages.md` § Recording a publish).
    pages: nil,
    # A chat step's contract (`docs/design/conversations.md` § A conversation that is a step),
    # string keys: `state`, `prompt` (the state's text), `visit`, `inputs` (the declared input
    # names), `produces` (the documents it must write, by name on disk), `optional` (documents
    # and pages), `outcomes` (each `%{"outcome", "to", "approve"}`), `pages` (the pages it must
    # write, by name) and `entered`, how the ticket arrived on this visit.
    # Nil for every other job.
    # The worker composes the manifest's § This step from it, which is why a worker has to speak
    # protocol 10 to be given one.
    step: nil,
    # What this job reaches through forge's MCP server when it starts, in words the platform
    # composed so that the worker needs no lookup, string keys: `reach`, `may`, `git` and, once a
    # person granted it more, `granted_by` (`docs/design/tokens.md` § A job's access). Filled at
    # run time and never stored. Nil for a command, which is given no MCP, and for a run built
    # before the key existed, whose manifest then says only that the server is there.
    access: nil,
    # How a person decided the job's request for access, which a run that was parked for it reads
    # when it resumes, string keys: `decision` (`"granted"` or `"refused"`), `granted` (what it
    # holds now, in words), `by` and `comment`. Filled at run time and never stored; nil for every
    # run that was not parked on a request.
    access_decision: nil,
    # Whether the ticket's jobs and chats may change its workflow, string keys, filled at run time
    # and never stored: `on` (the switch, as it is when the run starts) and `branch` (the ticket's
    # branch, which holds what they change). Nil reads as off, which is every run that was built
    # before the switch and every one of a project chat (`docs/design/own-workflow.md` § What a job
    # is told). The worker needs no protocol for it: it composes the preamble from it, and a worker
    # that does not know the key only fails to grant the permission.
    workflow_edits: nil
  ]

  @workflow_keys [
    :ticket,
    :state,
    :attempt,
    :prompt,
    :produces,
    :outcomes,
    :budget,
    :commit,
    :branch
  ]

  @type t :: %__MODULE__{
          job_id: String.t(),
          kind: :workflow | :chat | :command,
          command: %{String.t() => term()} | nil,
          may_invoke: %{String.t() => %{String.t() => pos_integer() | nil}},
          command_results: [%{String.t() => term()}],
          entered_commands: [%{String.t() => term()}],
          previous_changeset: String.t() | nil,
          base: String.t() | nil,
          outside: [%{String.t() => term()}],
          integration: %{String.t() => term()} | nil,
          secrets: [String.t()],
          secrets_gone: [String.t()],
          moving: %{String.t() => term()} | nil,
          attachments: %{String.t() => [%{String.t() => term()}]} | nil,
          pages: [%{String.t() => term()}] | nil,
          step: %{String.t() => term()} | nil,
          extension: %{String.t() => term()} | nil,
          start: %{String.t() => term()} | nil,
          access: %{String.t() => String.t() | nil} | nil,
          access_decision: %{String.t() => String.t() | nil} | nil,
          workflow_edits: %{String.t() => boolean() | String.t() | nil} | nil,
          ticket:
            %{number: pos_integer(), title: String.t(), ticket_type: String.t() | nil} | nil,
          state: String.t() | nil,
          attempt: pos_integer() | nil,
          prompt: String.t() | nil,
          prompt_path: String.t() | nil,
          env: String.t() | nil,
          model: String.t() | nil,
          effort: String.t() | nil,
          commit: String.t(),
          branch: String.t(),
          # At run time also `ticket_left` and `ticket_limit`, and `declared` and `lowered_by`
          # when the tokens are fewer than the state declared.
          budget: %{
            required(:turns) => pos_integer(),
            required(:tokens) => non_neg_integer(),
            # How long one run may take, in milliseconds: resolved when the job is made
            # (`ForgeCore.Workflow.timeout_ms/2`), and at run time the extension's if the job has
            # one. Absent from a spec stored before it existed.
            optional(:timeout_ms) => pos_integer(),
            optional(atom()) => term()
          },
          preamble_hash: String.t() | nil,
          replay: String.t() | nil,
          entered: %{String.t() => String.t() | nil} | nil,
          inputs: [Input.t()],
          absent_inputs: [String.t()],
          produces: [String.t()],
          optional: [String.t()],
          outcomes: [String.t()],
          permitted_children: [String.t()],
          answered_keys: [String.t()]
        }

  defmodule Input do
    @moduledoc """
    One pinned input: an artifact name, the version consumed, and its content. For the
    `changeset` input the version is the head commit the diff was taken at and `base` is the
    commit it was taken from: **the stored spec keeps the two and no diff** (`content` is nil),
    and the platform computes the diff from them when the job is handed to a worker
    (`docs/design/job-prompt.md` § The ticket's base). `base` is nil for every other input.
    """

    @enforce_keys [:name, :version, :content]
    defstruct [:name, :version, :content, :base]

    @type t :: %__MODULE__{
            name: String.t(),
            version: pos_integer() | String.t(),
            content: String.t() | nil,
            base: String.t() | nil
          }
  end

  @doc """
  The document whose front matter carries the outcome, or nil if none is produced.

  The name as the job writes it, so a presentation's marker is gone: a declared `deck.md!` is read
  back from `out/deck.md` and keyed under that name everywhere downstream.
  """
  @spec outcome_document(t()) :: String.t() | nil
  def outcome_document(%__MODULE__{produces: produces}),
    do: Workflow.outcome_document(produces)

  @doc """
  Whether this state promises the diff of its branch, i.e. whether its run's tree is an output
  at all. A state that declares no `changeset` has a scratch tree: nothing it leaves there is
  anyone's work, and nothing of it is committed (`docs/design/git-hosting.md` § Non-fast-forward
  on a ticket branch).
  """
  @spec changeset?(t()) :: boolean()
  def changeset?(%__MODULE__{produces: produces}),
    do: Workflow.changeset_artifact() in produces

  @doc """
  Declared outputs that are documents, i.e. files the agent must write — by the name on disk.

  A presentation is one of these: it is parsed, reported missing and reported invalid exactly as
  any other document is, and differs only in the kind the platform records it under
  (`presentation_outputs/1`). Its `!` is stripped here, which is why the worker needs to know
  nothing about the marker.
  """
  @spec document_outputs(t()) :: [String.t()]
  def document_outputs(%__MODULE__{produces: produces}),
    do: for(name <- produces, Workflow.document?(name), do: Workflow.produced_name(name))

  @doc """
  The groups of files this job writes, by directory name: an agent's declared `name/*`, a
  command's `outputs` (`docs/design/workflow-grammar-v1.md` § Semantics).
  """
  @spec group_outputs(t()) :: [String.t()]
  def group_outputs(%__MODULE__{kind: :command, command: command}),
    do: Enum.map((command || %{})["outputs"] || [], &Workflow.group_name/1)

  def group_outputs(%__MODULE__{produces: produces}),
    do: for(name <- produces, Workflow.group?(name), do: Workflow.group_name(name))

  @doc """
  The pages this job writes, by directory name: its declared `name@`, with the marker gone, which
  is why the worker needs to know nothing about it. Each is a directory of files under `out/<name>/`
  with `index.html` as its entry, and none is a document, a group or a presentation. Empty for a
  command, which may not declare one, and for a chat, which declares nothing
  (`docs/design/pages.md`).
  """
  @spec page_outputs(t()) :: [String.t()]
  def page_outputs(%__MODULE__{produces: produces}), do: Workflow.page_names(produces)

  @doc """
  The names, as recorded, of this job's outputs that are presentations rather than documents.

  What the platform reads to decide an arriving document's kind. A chat and a command never carry
  one — neither shape may declare the marker (`ForgeCore.Workflow.Validator`) — so this is empty
  for them without a clause of its own.
  """
  @spec presentation_outputs(t()) :: [String.t()]
  def presentation_outputs(%__MODULE__{produces: produces}),
    do: for(name <- produces, Workflow.presentation?(name), do: Workflow.presentation_name(name))

  @doc """
  Declared documents this job may finish without writing, by the name on disk.

  Everything else in `produces` is a contract: a job that ends without writing it has outcome
  `error`. Empty for a chat and for a command, neither of which may declare one.
  """
  @spec optional_outputs(t()) :: [String.t()]
  def optional_outputs(%__MODULE__{optional: optional}), do: optional

  @spec to_json(t()) :: String.t()
  def to_json(%__MODULE__{} = spec) do
    spec
    |> Map.from_struct()
    |> Map.update!(:inputs, fn inputs -> Enum.map(inputs, &Map.from_struct/1) end)
    |> Jason.encode!(pretty: true)
  end

  @spec from_json(String.t()) :: {:ok, t()} | {:error, term()}
  def from_json(json) when is_binary(json) do
    with {:ok, map} <- Jason.decode(json) do
      {:ok, from_map(map)}
    end
  end

  @doc "Builds a spec from a map with string or atom keys, as stored on the job row."
  @spec from_map(map()) :: t()
  def from_map(map) when is_map(map) do
    get = fn key -> Map.get(map, to_string(key)) || Map.get(map, key) end

    %__MODULE__{
      job_id: get.(:job_id),
      kind: kind(get.(:kind)),
      ticket: ticket_from_map(get.(:ticket)),
      state: get.(:state),
      attempt: get.(:attempt),
      prompt: get.(:prompt),
      prompt_path: get.(:prompt_path),
      env: get.(:env),
      model: get.(:model),
      effort: get.(:effort),
      commit: get.(:commit),
      branch: get.(:branch),
      budget: budget_from_map(get.(:budget)),
      preamble_hash: get.(:preamble_hash),
      replay: get.(:replay),
      entered: entered_from_map(get.(:entered)),
      inputs: Enum.map(or_default(get, :inputs, []), &input_from_map/1),
      absent_inputs: or_default(get, :absent_inputs, []),
      command: get.(:command),
      may_invoke: or_default(get, :may_invoke, %{}),
      command_results: or_default(get, :command_results, []),
      entered_commands: or_default(get, :entered_commands, []),
      previous_changeset: get.(:previous_changeset),
      base: get.(:base),
      outside: or_default(get, :outside, []),
      integration: get.(:integration),
      produces: or_default(get, :produces, []),
      optional: or_default(get, :optional, []),
      outcomes: or_default(get, :outcomes, ["done"]),
      permitted_children: or_default(get, :permitted_children, []),
      answered_keys: or_default(get, :answered_keys, []),
      secrets: or_default(get, :secrets, []),
      secrets_gone: or_default(get, :secrets_gone, []),
      moving: moving_from_map(get.(:moving)),
      attachments: attachments_from_map(get.(:attachments)),
      pages: pages_from_map(get.(:pages)),
      step: step_from_map(get.(:step)),
      extension: extension_from_map(get.(:extension)),
      start: start_from_map(get.(:start)),
      access: words_from_map(get.(:access), ~w(reach may git granted_by)),
      access_decision: words_from_map(get.(:access_decision), ~w(decision granted by comment)),
      workflow_edits: workflow_edits_from_map(get.(:workflow_edits))
    }
  end

  # String keys whichever way it arrived; `on` a real boolean, so a stored `false` is not read as
  # absent by `nested/2`'s `||`.
  defp workflow_edits_from_map(nil), do: nil

  defp workflow_edits_from_map(map),
    do: %{"on" => nested(map, :on) == true, "branch" => nested(map, :branch)}

  # Every entry's keys present whichever way the spec arrived, so the manifest and the worker read
  # them by string and a spec built in memory renders as one read back from the row. Nil stays nil:
  # a run that was told nothing of pages is not one told there are none.
  defp pages_from_map(nil), do: nil

  defp pages_from_map(pages) when is_list(pages) do
    Enum.map(pages, fn page ->
      %{
        "name" => nested(page, :name),
        "version" => nested(page, :version),
        "files" => nested(page, :files) || %{},
        "keys" => nested(page, :keys) || 0,
        "read_only" => nested(page, :read_only),
        "by" => nested(page, :by),
        "at" => nested(page, :at)
      }
    end)
  end

  # Both lists always, so the manifest folds over them whichever way the spec arrived.
  defp attachments_from_map(nil), do: nil

  defp attachments_from_map(map),
    do: %{
      "files" => nested(map, :files) || [],
      "not_received" => nested(map, :not_received) || []
    }

  # String keys whichever way it arrived, for the reason `moving` is.
  # String keys whichever way it arrived, for the reason `moving` is: the manifest reads them by
  # string.
  defp words_from_map(nil, _keys), do: nil
  defp words_from_map(map, keys), do: Map.new(keys, fn key -> {key, nested(map, key)} end)

  defp start_from_map(nil), do: nil

  defp start_from_map(map) do
    ~w(way previous_attempt previous_ended size)
    |> Map.new(fn key -> {key, nested(map, key)} end)
    # A boolean, so `nested/2`'s `||` would read a stored `false` as absent.
    |> Map.put("instructions_changed", nested(map, :instructions_changed) == true)
  end

  defp extension_from_map(nil), do: nil

  defp extension_from_map(map) do
    Map.new(
      ~w(number tokens turns note exhausted used_tokens used_turns runs later_run),
      fn key ->
        {key, nested(map, key)}
      end
    )
  end

  # String keys whichever way it arrived, for the reason `moving` is.
  defp step_from_map(nil), do: nil

  defp step_from_map(map) do
    %{
      "state" => nested(map, :state),
      "prompt" => nested(map, :prompt) || "",
      "visit" => nested(map, :visit) || 1,
      "inputs" => nested(map, :inputs) || [],
      "produces" => nested(map, :produces) || [],
      "pages" => nested(map, :pages) || [],
      "optional" => nested(map, :optional) || [],
      "outcomes" => Enum.map(nested(map, :outcomes) || [], &step_outcome/1),
      "entered" => entered_from_map(nested(map, :entered))
    }
  end

  defp step_outcome(map),
    do: %{
      "outcome" => nested(map, :outcome),
      "to" => nested(map, :to),
      "approve" => nested(map, :approve) || []
    }

  # String keys whichever way it arrived, for the reason `entered` is: the manifest reads it by
  # string, and a spec built in memory and one read back from the row must render the same.
  defp moving_from_map(nil), do: nil

  defp moving_from_map(map) do
    %{
      "transitions" => nested(map, :transitions) || [],
      "jumps" => nested(map, :jumps) || [],
      "pending" => nested(map, :pending),
      "job_live" => nested(map, :job_live) == true,
      "workflow_broken" => nested(map, :workflow_broken) == true
    }
  end

  # A key the map leaves out comes back as its empty value, never nil: every caller folds over it.
  # A function rather than `||` inline, which Credo counts as a branch each.
  defp or_default(get, key, default), do: get.(key) || default

  # A conversation's spec carries no ticket and no budget, and a round trip must give back the
  # nil rather than a map of nils — `%{number: nil, title: nil}` is truthy, and every `if
  # spec.ticket` downstream would take the wrong branch.
  defp ticket_from_map(nil), do: nil
  # `ticket_type` is absent from a spec made before ticket types: the single workflow file.
  defp ticket_from_map(map),
    do: %{
      number: nested(map, :number),
      title: nested(map, :title),
      ticket_type: nested(map, :ticket_type)
    }

  # String keys whichever way it arrived, because the manifest reads it by string and a spec built
  # in memory and one read back from the row must render the same.
  defp entered_from_map(nil), do: nil

  defp entered_from_map(map) do
    entered = %{
      "from" => nested(map, :from),
      "outcome" => nested(map, :outcome),
      "by" => nested(map, :by),
      "comment" => nested(map, :comment)
    }

    # Only from a command state, so every other arrival keeps the shape it always had.
    entered =
      case nested(map, :batch) do
        nil -> entered
        batch -> Map.put(entered, "batch", batch)
      end

    # Only a jump says so (`docs/design/job-prompt.md` § How the job arrived): no transition of the
    # workflow led here.
    entered = if nested(map, :jump) == true, do: Map.put(entered, "jump", true), else: entered

    # Only a run again of a state whose workflow change was not applied says so
    # (`docs/design/own-workflow.md` § Running the state again): `commit`, `why`, `stays_on`.
    case nested(map, :workflow_refused) do
      nil ->
        entered

      refused ->
        Map.put(entered, "workflow_refused", %{
          "commit" => nested(refused, :commit),
          "why" => nested(refused, :why),
          "stays_on" => nested(refused, :stays_on)
        })
    end
  end

  defp budget_from_map(nil), do: nil

  # `turns` and `tokens` always; the rest only when the platform added them at run time — the
  # ticket's allowance, and what a lowered budget was lowered from and by — so a budget stated on
  # its own keeps the shape it always had. A spec stored before budgets were counted in tokens
  # carries `cost` in dollars (and `declared` and `ticket_*` in dollars with it): every one of those
  # is converted at `ForgeCore.Usage.per_dollar/0`, so a job already pending runs on.
  defp budget_from_map(map) do
    legacy? = nested(map, :tokens) == nil and nested(map, :cost) != nil

    # `lowered_by` is the *name* of the limit that bound (a string), and `dollars/1` hands a
    # non-number back as it was, so exempting it here is an **equivalent mutant**: removing
    # `:lowered_by` from the exemption changes nothing observable. Kept so the intent is written
    # down. `timeout_ms` is milliseconds and a number, so *it* is not equivalent: a spec stored
    # with dollars and a timeout would have the timeout turned into tokens.
    convert = fn key, value ->
      if legacy? and key not in [:lowered_by, :timeout_ms], do: dollars(value), else: value
    end

    tokens = if legacy?, do: dollars(nested(map, :cost)), else: nested(map, :tokens)

    [:ticket_left, :ticket_limit, :declared, :lowered_by, :timeout_ms]
    |> Enum.reduce(%{turns: nested(map, :turns), tokens: tokens}, fn key, budget ->
      case nested(map, key) do
        nil -> budget
        value -> Map.put(budget, key, convert.(key, value))
      end
    end)
  end

  defp dollars(value) when is_number(value), do: ForgeCore.Usage.from_dollars(value)
  defp dollars(value), do: value

  # Named rather than converted, and a kind nobody knows is refused as `Result` refuses a status it
  # does not know: a spec whose kind is guessed runs the wrong job.
  defp kind(nil), do: :workflow
  defp kind(kind) when kind in ["chat", :chat], do: :chat
  defp kind(kind) when kind in ["workflow", :workflow], do: :workflow
  defp kind(kind) when kind in ["command", :command], do: :command
  defp kind(other), do: raise(ArgumentError, "unknown job kind: #{inspect(other)}")

  @doc """
  Checks that a workflow spec has everything a workflow job needs, now that the struct cannot.

  Called where a spec is built, not where one is read: a spec that reaches the worker incomplete
  is a job that fails on the machine after a credential has been minted and a slice made.
  """
  @spec validate(t()) :: :ok | {:error, [atom()]}
  def validate(%__MODULE__{kind: :chat} = spec) do
    if spec.job_id && spec.branch, do: :ok, else: {:error, [:job_id, :branch]}
  end

  # A command runs a script at a commit, and neither can be guessed on the machine.
  def validate(%__MODULE__{kind: :command} = spec) do
    command = spec.command || %{}

    missing =
      [
        job_id: spec.job_id,
        branch: spec.branch,
        script: command["script"] || command["script_base64"],
        at: command["at"]
      ]
      |> Enum.filter(fn {_key, value} -> is_nil(value) end)
      |> Enum.map(&elem(&1, 0))

    cond do
      missing != [] -> {:error, missing}
      not valid_script_base64?(command["script_base64"]) -> {:error, [:script_base64]}
      true -> :ok
    end
  end

  def validate(%__MODULE__{} = spec) do
    case Enum.filter(@workflow_keys, &is_nil(Map.fetch!(spec, &1))) do
      [] -> :ok
      missing -> {:error, missing}
    end
  end

  # Absent is fine: the text is in `script`. Present, it has to decode, or the worker would fail
  # a job on the machine, after its credential was minted, for bytes the platform could have refused.
  defp valid_script_base64?(nil), do: true

  defp valid_script_base64?(encoded) when is_binary(encoded),
    do: match?({:ok, _bytes}, Base.decode64(encoded))

  defp valid_script_base64?(_other), do: false

  defp input_from_map(map) do
    %Input{
      name: nested(map, :name),
      version: nested(map, :version),
      content: nested(map, :content),
      base: nested(map, :base)
    }
  end

  defp nested(nil, _key), do: nil
  defp nested(map, key), do: Map.get(map, to_string(key)) || Map.get(map, key)
end
