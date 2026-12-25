defmodule Forge.Jobs do
  @moduledoc """
  Jobs: creating one from a ticket's state (building the immutable spec), assigning it to a
  worker, and recording what it produced. The engine decides what happens to the ticket
  afterwards; see `Forge.Engine`.

  Jobs are rows. Anything may create a `pending` job; `Forge.Jobs.Scheduler` assigns them to
  a worker over the channel (`docs/design/worker-channel.md`) and the channel brings back
  events, a result, or a hibernation. The platform runs nothing itself: it has not compiled
  the worker in since milestone 3.
  """

  import Ecto.Query, only: [from: 2, dynamic: 2]

  alias Ecto.Multi

  alias Forge.{
    Artifacts,
    Attachments,
    Backlog,
    Conversations,
    Credentials,
    Engine,
    Events,
    Git,
    Grants,
    Pages,
    Projects,
    Proposals,
    Repo,
    Secrets,
    Spend,
    Storage,
    Tickets,
    Workers
  }

  alias Forge.Events.Event
  alias Forge.Git.{Tokens, Url}
  alias Forge.Jobs.{Blobs, Commands, Extension, Extensions, Job, Run, Runs, Start, Swap}
  alias Forge.Projects.Project
  alias Forge.Tickets.Ticket
  alias Forge.Workers.Worker
  alias ForgeCore.Document
  alias ForgeCore.Job.{Result, Spec}
  alias ForgeCore.Job.Spec.Input
  alias ForgeCore.{Prompt, Workflow}
  alias ForgeCore.Workflow.State

  require Logger

  # The worker protocols commands, and then questions as a headline and a sentence, arrived in
  # (`docs/design/worker-channel.md` § Versions). Facts about when, fixed once true.
  @commands_protocol 2
  @questions_protocol 3
  @integration_protocol 5
  @secrets_protocol 6
  @optional_outputs_protocol 7
  @merge_protocol 8
  # A workflow job and a conversation are given forge's MCP server and a credential of its own for it,
  # and may ask for more (`docs/design/worker-channel.md` § Protocol 21). It replaced the archive
  # folder, which was protocol 9.
  @mcp_protocol 21

  # A worker counts weighted tokens during the run and reports `usage`, which the platform now
  # records instead of a dollar figure; one that does not would run a job uncapped. Every kind of
  # job needs it, commands included, so a protocol-10 worker takes nothing
  # (`docs/design/worker-channel.md` § Protocol 11).
  @usage_protocol 11
  # A job a person extended: its spec carries the `extension` the worker composes the prompt's
  # opening from, which a worker from before drops without a word (`docs/design/worker-channel.md`
  # § Protocol 12).
  @extension_protocol 12
  @step_protocol 10
  # A workflow job whose arrival is a jump (`docs/design/worker-channel.md` § Protocol 12).
  @jump_protocol 12
  # Every agent job and chat: the assignment carries the files people attached, which a worker from
  # before drops without a word, and a pool can change after a job is scheduled
  # (`docs/design/worker-channel.md` § Protocol 13).
  @attachments_protocol 13
  # Every job of every kind: the worker clones, resets and pushes with Git LFS, and one from before
  # would check out pointer stubs without a word (`docs/design/worker-channel.md` § Protocol 14).
  @lfs_protocol 14
  # A conversation: the worker queues its messages and reports their delivery itself, which a
  # button on a queued message and its guard rest on (`docs/design/worker-channel.md` § Protocol 15).
  @chat_protocol 15
  # Every agent job and chat: the assignment carries the ticket's pages and the worker sets
  # `FORGE_PAGES_URL`, which a worker from before drops without a word, and a ticket can gain a page
  # after a job is scheduled (`docs/design/worker-channel.md` § Protocol 16).
  @pages_protocol 16
  # A job pushes with a lease and reports a branch that moved under it (`docs/design/worker-channel.md`
  # § Protocol 17): an older worker would force-push over what someone else pushed.
  @lease_protocol 17
  # A job for a Windows machine, and a command script that is not text
  # (`docs/design/worker-channel.md` § Protocol 20). The same number for both: they arrived together.
  @windows_protocol 20

  # A run that carries a session on — resumes or compacts it — needs a worker that can compact and
  # that refuses to start cold when told the session is required, and one that reports the size of
  # a run's context (`docs/design/worker-channel.md` § Protocol 22, ticket 119).
  @start_protocol 22

  # How many of the merges that landed on the default branch since a ticket's base an integrating
  # job is told about by name; the rest are counted (`docs/design/job-prompt.md` § Integrating the
  # default branch).
  @landed_shown 20

  # How much of a command's log a state reading it as an input is handed: its first and last bytes,
  # a quarter of a document's size in all (`docs/design/workflow-grammar-v1.md` § Inputs).
  @log_input_head 64 * 1024
  @log_input_tail 192 * 1024

  # -- creation -------------------------------------------------------------------------------

  @doc """
  Adds the creation of a pending job for `state_name` to `multi` under `key`.

  `entered` is how the ticket came into the state — `%{"from", "outcome", "by", "comment"}` from
  the transition that is creating the job — and nil for the ticket's first state. It goes into the
  spec so the job is told why it is here (`docs/design/job-prompt.md` § How the job arrived).

  `start:` (an option) is the request for how the attempt begins (`Forge.Jobs.Start.request/3`):
  what the workflow declares for the entry, or what a person chose in the act that made it. The
  workflow's own when absent. `Forge.Jobs.Start.decide/2` turns it, with the previous attempt's
  facts, into the way (fresh, resume or compact) and who chose it, and the job is written with
  both (`docs/design/workflow-grammar-v1.md` § How a return starts). A carried start names the
  attempt it carries on from in `resume_from_id`.
  """
  @spec put_create(
          Multi.t(),
          term(),
          Ticket.t(),
          Workflow.t(),
          String.t(),
          map() | nil,
          keyword()
        ) ::
          Multi.t()
  def put_create(
        multi,
        key,
        %Ticket{} = ticket,
        %Workflow{} = workflow,
        state_name,
        entered \\ nil,
        opts \\ []
      ) do
    multi
    |> Multi.run(key, fn repo, _ ->
      with {:ok, spec} <- build_spec(repo, ticket, workflow, state_name, entered),
           # The one place a workflow spec is built, and so the one place the keys the struct
           # can no longer enforce are checked. A spec that reaches the worker incomplete is a
           # job that fails on the machine, after a credential has been minted and a slice made.
           :ok <- Spec.validate(spec) do
        resources = resources(workflow, state_name)
        request = opts[:start] || Start.resolve(workflow, state_name, nil)
        facts = Start.facts(repo, ticket.id, state_name, spec.attempt, spec)
        decision = Start.decide(request, facts)

        repo.insert(
          Job.create_changeset(
            %Job{id: spec.job_id},
            Map.merge(Start.columns(decision), %{
              kind: :workflow,
              ticket_id: ticket.id,
              project_id: ticket.project_id,
              state: state_name,
              attempt: spec.attempt,
              harness:
                resolve_harness(Workflow.state(workflow, state_name).harness, ticket.project_id),
              resume_from_id: decision.from,
              restart_id: Keyword.get(opts, :restart_id),
              spec: spec |> Spec.to_json() |> Jason.decode!(),
              memory_max: resources.memory,
              cores: resources.cores,
              os: Workflow.os(workflow, state_name),
              secret_names: Workflow.state(workflow, state_name).secrets
            })
          )
        )
      end
    end)
    |> Events.log({key, :event}, "job.created", :system, fn changes ->
      job = changes[key]

      %{
        ticket_id: ticket.id,
        job_id: job.id,
        payload: %{"state" => state_name, "attempt" => job.attempt}
      }
    end)
  end

  @doc """
  Adds opening the conversation of a chat step to `multi` under `key`: the `:chat` row naming the
  state, its `chat.opened` event and nothing else (`docs/design/conversations.md` § A conversation
  that is a step). `attempt` is the visit — the step's conversations on this ticket so far, plus
  one — and `entered` is how the ticket came in, kept on the event for the manifest.

  The branch is `put_step_branch/4`'s, because a first state is entered before the ticket's own
  branch exists and a chat's is cut from that one.
  """
  @spec put_create_step(Multi.t(), term(), Ticket.t(), Workflow.t(), String.t(), map() | nil) ::
          Multi.t()
  def put_create_step(multi, key, %Ticket{} = ticket, %Workflow{} = workflow, state_name, entered) do
    %State{} = state = Workflow.state(workflow, state_name)
    resources = resources(workflow, state_name)

    multi
    |> Multi.run(key, fn repo, _changes ->
      repo.insert(
        Job.create_changeset(%Job{id: Ecto.UUID.generate()}, %{
          kind: :chat,
          ticket_id: ticket.id,
          project_id: ticket.project_id,
          state: state_name,
          attempt: next_visit(repo, ticket.id, state_name),
          model: state.model,
          effort: state.effort,
          harness: resolve_harness(state.harness, ticket.project_id),
          memory_max: resources.memory,
          cores: resources.cores,
          os: Workflow.os(workflow, state_name),
          secret_names: state.secrets
        })
      )
    end)
    |> Events.log({key, :event}, "chat.opened", :system, fn changes ->
      chat = changes[key]

      %{
        ticket_id: ticket.id,
        job_id: chat.id,
        payload: %{
          "branch" => chat_branch(chat),
          "secrets" => chat.secret_names,
          "step" => %{"state" => state_name, "visit" => chat.attempt, "entered" => entered}
        }
      }
    end)
  end

  @doc "Cuts a chat step's branch from the ticket's, once the ticket's exists."
  @spec put_step_branch(Multi.t(), term(), Job.t(), Ticket.t()) :: Multi.t()
  def put_step_branch(multi, key, %Job{} = chat, %Ticket{} = ticket) do
    Multi.run(multi, key, fn _repo, _changes ->
      repo_path = ticket.project_id |> Projects.get!() |> Projects.repo_path()
      branch = chat_branch(chat)

      with :ok <- Git.create_branch(repo_path, branch, "refs/heads/" <> ticket.branch) do
        {:ok, branch}
      end
    end)
  end

  # The step's conversations on this ticket so far, as `next_attempt/3` counts a job's.
  defp next_visit(repo, ticket_id, state_name) do
    (repo.one(
       from j in Job,
         where: j.ticket_id == ^ticket_id and j.state == ^state_name and j.kind == :chat,
         select: max(j.attempt)
     ) || 0) + 1
  end

  @doc """
  A chat step's contract, string keys, for the manifest and the page
  (`docs/design/conversations.md` § A conversation that is a step): the declared inputs and
  documents, and each outcome with the state it leads to and what it approves. `entered` is how
  this visit began, from the conversation's `chat.opened` event.
  """
  @spec step_contract(Workflow.t(), String.t(), pos_integer(), map() | nil) :: map() | nil
  def step_contract(%Workflow{} = workflow, state_name, visit, entered) do
    case Workflow.state(workflow, state_name) do
      %State{} = state ->
        %{
          "state" => state_name,
          "visit" => visit,
          "inputs" => state.inputs,
          "produces" => for(name <- state.produces, Workflow.document?(name), do: name),
          # A step's pages, by name without the marker: the one thing but documents a chat step may
          # declare (`docs/design/workflow-grammar-v1.md` § Chat steps).
          "pages" => Workflow.page_names(state.produces),
          "optional" => state.optional,
          "outcomes" => step_outcomes(workflow, state),
          "entered" => entered
        }

      nil ->
        nil
    end
  end

  defp step_outcomes(workflow, %State{name: name, outcomes: outcomes}) do
    edges = Workflow.transitions_from(workflow, name)

    for outcome <- outcomes || [Workflow.default_outcome()],
        edge <- Enum.filter(edges, &(ForgeCore.Workflow.Transition.outcome(&1) == outcome)),
        do: %{
          "outcome" => outcome,
          "to" => edge.to,
          # What taking it records, which out of an integrating state into a merge includes the
          # changeset whether the edge lists it or not (`ForgeCore.Workflow.approving/2`).
          "approve" => ForgeCore.Workflow.approving(workflow, edge).approve
        }
  end

  @doc """
  What a job in `state_name` is admitted with: the workflow's chain, then the platform's.

  `ForgeCore.Workflow.resources/2` walks the part `forge_core` can see — the state's
  declaration, then the workflow's `defaults` — and leaves a field nil when nobody said, because
  core has no configuration to read the last link from. This is that last link
  (`docs/design/provisioning.md` § What a job asks for).

  **The resolved figures live on the job row and nowhere else.** Putting them in `spec` as well
  would be two copies of one decision that can disagree, and the row is the one the scheduler
  sums. The assignment carries them to the worker from the row.
  """
  @spec resources(Workflow.t(), String.t()) :: %{memory: pos_integer(), cores: pos_integer()}
  def resources(%Workflow{} = workflow, state_name),
    do: admitted(Workflow.resources(workflow, state_name))

  @doc """
  A declaration's figures with the platform's last link filled in: what a field nobody declared
  is admitted as. `resources/2` for a job state, and a command's chain for a command
  (`ForgeCore.Workflow.command_resources/3`).
  """
  @spec admitted(ForgeCore.Workflow.Resources.t()) :: %{
          memory: pos_integer(),
          cores: pos_integer()
        }
  def admitted(declared) do
    %{
      memory: declared.memory || Workers.slice_bytes(),
      cores: declared.cpu || Workers.default_cores()
    }
  end

  @doc """
  What a job with no workflow behind it is admitted with — a chat, which declares nothing.

  **Its own number, and not the build slice it used to borrow.** `Workers.chat_slice_bytes/0`
  says why; the short of it is that `resources` is a workflow state's grammar, a chat has no
  state, and inheriting a cold build's peak reserved a machine's worth of memory to run an
  agent that talks. Cores stay `default_cores/0`: the gate counts whole cores, and what a unit
  actually runs at is `CPUWeight`, which is a share rather than a quota.
  """
  @spec default_resources() :: %{memory: pos_integer(), cores: pos_integer()}
  def default_resources,
    do: %{memory: Workers.chat_slice_bytes(), cores: Workers.default_cores()}

  defp build_spec(repo, %Ticket{} = ticket, %Workflow{} = workflow, state_name, entered) do
    %State{} = state = Workflow.state(workflow, state_name)
    project = Projects.get!(ticket.project_id)
    repo_path = Projects.repo_path(project)
    job_id = Ecto.UUID.generate()

    with {:ok, prompt} <- read_prompt(repo_path, ticket.workflow_commit, state.prompt),
         {:ok, inputs, absent} <- inputs(repo, ticket, repo_path, workflow, state) do
      {:ok,
       %Spec{
         job_id: job_id,
         ticket: %{number: ticket.number, title: ticket.title, ticket_type: ticket.ticket_type},
         state: state_name,
         attempt: next_attempt(repo, ticket.id, state_name),
         prompt: prompt,
         prompt_path: state.prompt,
         env: state.env,
         model: state.model,
         effort: state.effort,
         commit: ticket.workflow_commit,
         branch: ticket.branch,
         budget: %{
           turns: state.budget.turns,
           tokens: state.budget.tokens,
           # Fixed here with the rest of the budget, whichever of the state, the workflow's
           # `defaults` or the engine's default said it: a re-pin moves none of a job that exists
           # (`docs/design/workflow-grammar-v1.md` § Timeout).
           timeout_ms: Workflow.timeout_ms(workflow, state_name)
         },
         preamble_hash: Prompt.preamble_hash(),
         inputs: inputs,
         absent_inputs: absent,
         entered: entered,
         may_invoke: grants(state),
         produces: state.produces,
         optional: state.optional,
         outcomes: state.outcomes,
         permitted_children: [],
         integration: integration(workflow, state_name, project)
       }}
    end
  end

  # Only the branch's name is stored: what conflicted and what landed are read when the job runs
  # (`runtime_spec/4`), so a job that waited reads the state of things then.
  defp integration(workflow, state_name, project) do
    if Workflow.integrating?(workflow, state_name),
      do: %{"default_branch" => project.default_branch}
  end

  # String keys, as the spec crosses the wire in JSON and is read back from the row.
  defp grants(%State{may_invoke: grants}) do
    Map.new(grants, fn {name, grant} ->
      {name, %{"max" => grant.max, "concurrent" => grant.concurrent}}
    end)
  end

  # An optional input that has not been written is left out and named, and a required one that
  # is missing still fails the creation — it is the platform's guarantee that it exists, so its
  # absence is a bug to hear about rather than a state to run in
  # (`docs/design/workflow-grammar-v1.md` § Inputs).
  defp inputs(repo, ticket, repo_path, workflow, %State{name: state_name, inputs: names}) do
    Enum.reduce_while(names, {:ok, [], []}, fn name, {:ok, found, absent} ->
      case input(repo, ticket, repo_path, name) do
        {:ok, input} ->
          {:cont, {:ok, found ++ [input], absent}}

        {:error, {:missing_input, ^name}} = error ->
          missing(Workflow.required_input?(workflow, state_name, name), error, found, absent)

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  defp missing(true = _required, error, _found, _absent), do: {:halt, error}

  defp missing(false, {:error, {:missing_input, name}}, found, absent),
    do: {:cont, {:ok, found, absent ++ [name]}}

  defp input(_repo, ticket, repo_path, "changeset") do
    # **The diff is not stored**: the row keeps the commit and the base it was taken from, and
    # `assignment_for/4` computes the diff at hand-out (`with_diff/2`) from those two
    # (`docs/design/job-prompt.md` § The ticket's base). The base is recorded because an update step
    # moves the ticket's, and a job made before the move is still diffed from the one it was made on.
    with {:ok, head} <- Git.resolve(repo_path, "refs/heads/" <> ticket.branch) do
      {:ok, %Input{name: "changeset", version: head, base: ticket.base_commit, content: nil}}
    end
  end

  defp input(repo, ticket, _repo_path, name) do
    query =
      from v in Forge.Artifacts.Version,
        join: a in assoc(v, :artifact),
        where: a.ticket_id == ^ticket.id and a.name == ^name,
        order_by: [desc: v.version],
        limit: 1

    case repo.one(query) do
      nil -> {:error, {:missing_input, name}}
      version -> input_version(name, version)
    end
  end

  defp input_version(name, %{content: content} = version) when is_binary(content),
    do: {:ok, %Input{name: name, version: version.version, content: content}}

  # A command's log, the one blob a state may read (`docs/design/workflow-grammar-v1.md` § Inputs).
  # Inlined like a document, so the worker needs nothing new to hand it over, and cut to its two
  # ends so a runaway build cannot make every later job's spec the size of its log. A log the
  # store cannot give back is an input not written: such an input is always optional.
  defp input_version(name, version) do
    case Artifacts.excerpt(version, @log_input_head, @log_input_tail) do
      {:ok, text} ->
        {:ok, %Input{name: name, version: version.version, content: text}}

      {:error, reason} ->
        Logger.warning("could not read #{name} version #{version.version}: #{inspect(reason)}")
        {:error, {:missing_input, name}}
    end
  end

  @doc """
  What a job's compaction took its context from and to, `%{before: n, after: n}`, or nil when none
  of its runs compacted: the largest of each, where more than one did.
  """
  @spec compaction(Job.t()) :: %{before: non_neg_integer(), after: non_neg_integer()} | nil
  def compaction(%Job{start: :compact, id: id}), do: compaction(id)
  def compaction(%Job{}), do: nil

  def compaction(job_id) when is_binary(job_id) do
    Repo.one(
      from r in Run,
        where: r.job_id == ^job_id and not is_nil(r.compacted_before),
        select: %{before: max(r.compacted_before), after: max(r.compacted_after)}
    )
    |> case do
      %{before: nil} -> nil
      found -> found
    end
  end

  @doc """
  The transition that put the ticket in the state of `job` when the workflow's own `start` began it:
  the latest `transition.taken` into the state (a jump is no transition) before the job was made,
  as `%{from, to, outcome}`; nil where none is found. For the job page's *chosen by*.
  """
  @spec entering_transition(Job.t()) ::
          %{from: String.t(), to: String.t(), outcome: String.t() | nil} | nil
  def entering_transition(%Job{ticket_id: ticket_id, state: state, inserted_at: made}) do
    # An event's time is to the second, a job's to the microsecond.
    at = DateTime.truncate(made, :second)

    Repo.all(
      from e in Event,
        where:
          e.ticket_id == ^ticket_id and e.type == "transition.taken" and
            fragment("?->>'to'", e.payload) == ^state and e.inserted_at <= ^at,
        order_by: [desc: e.seq],
        select: e.payload
    )
    |> Enum.find(&(&1["jump"] != true))
    |> case do
      nil -> nil
      payload -> %{from: payload["from"], to: payload["to"], outcome: payload["outcome"]}
    end
  end

  @doc """
  What an attempt of `state_name` would be given as instructions now: the prompt read at the
  ticket's pin and the preamble's hash — the two things a session began with that decide whether
  it is carried on (`Forge.Jobs.Start`). Nil where the prompt cannot be read.
  """
  @spec instructions(Ticket.t(), Workflow.t(), String.t()) :: map() | nil
  def instructions(%Ticket{} = ticket, %Workflow{} = workflow, state_name) do
    repo_path = ticket.project_id |> Projects.get!() |> Projects.repo_path()

    case read_prompt(
           repo_path,
           ticket.workflow_commit,
           Workflow.state(workflow, state_name).prompt
         ) do
      {:ok, prompt} -> %{prompt: prompt, preamble_hash: Prompt.preamble_hash()}
      {:error, _reason} -> nil
    end
  end

  # The agent's attempt of `state_name` before attempt `attempt`, the one a fork carries on from
  # and a second review reads what changed since. An agent's own, not a command's: the commands
  # it invokes share its state's name and number their own attempts (`next_attempt/3`).
  @doc false
  def previous_attempt(ticket_id, state_name, attempt) do
    from j in Job,
      where:
        j.ticket_id == ^ticket_id and j.state == ^state_name and j.kind == :workflow and
          j.attempt == ^(attempt - 1)
  end

  # An agent's attempts, not its commands': they share its state, and count their own
  # (`Forge.Jobs.Commands`).
  @doc false
  def next_attempt(repo, ticket_id, state_name) do
    (repo.one(
       from j in Job,
         where: j.ticket_id == ^ticket_id and j.state == ^state_name and j.kind == :workflow,
         select: max(j.attempt)
     ) || 0) + 1
  end

  # -- reading --------------------------------------------------------------------------------

  @spec get!(String.t()) :: Job.t()
  def get!(id), do: Repo.get!(Job, id)

  @doc """
  Gets a job, or nil.

  For ids that arrive from a worker: a message addressing a job that does not exist, or an id
  that is not a UUID at all, is a refusal rather than a crash on the channel.
  """
  @spec get(String.t()) :: Job.t() | nil
  def get(id) do
    Repo.get(Job, id)
  rescue
    Ecto.Query.CastError -> nil
  end

  @doc """
  A ticket's workflow jobs, oldest first — the ticket's timeline.

  Conversations about the ticket are excluded, and that is the point: every reader of this walks
  the workflow. The timeline chunks by state, so a chat would draw as a visit to a state named
  nothing; the CLI renders a state per row; the operator looks here for a job waiting on a
  question. Conversations are `chats_for_ticket/1`, which is a different list because it is a
  different thing.
  """
  @spec for_ticket(String.t()) :: [Job.t()]
  def for_ticket(ticket_id) do
    Repo.all(
      from j in Job,
        where: j.ticket_id == ^ticket_id and j.kind == :workflow,
        order_by: j.inserted_at
    )
  end

  @doc """
  A ticket's command jobs, oldest first (`docs/design/commands.md`). Apart from `for_ticket/1`,
  whose callers name what they build by a job's state and attempt, and a command's attempt counts
  the ticket's commands rather than its state's visits.
  """
  @spec commands_for_ticket(String.t()) :: [Job.t()]
  def commands_for_ticket(ticket_id) do
    Repo.all(
      from j in Job,
        where: j.ticket_id == ^ticket_id and j.kind == :command,
        order_by: j.inserted_at
    )
  end

  @doc "The live conversation of the ticket's chat step `state`, or nil."
  @spec live_step(String.t(), String.t()) :: Job.t() | nil
  def live_step(ticket_id, state) do
    Repo.one(
      from j in Job,
        where:
          j.ticket_id == ^ticket_id and j.state == ^state and j.kind == :chat and
            j.status in [:pending, :running],
        limit: 1
    )
  end

  @doc "Every conversation that is a chat step's of the ticket, oldest first."
  @spec step_chats_for_ticket(String.t()) :: [Job.t()]
  def step_chats_for_ticket(ticket_id) do
    Repo.all(
      from j in Job,
        where: j.ticket_id == ^ticket_id and j.kind == :chat and not is_nil(j.state),
        order_by: j.inserted_at
    )
  end

  @doc "Every live conversation that is a step of the ticket."
  @spec live_step_chats(String.t()) :: [Job.t()]
  def live_step_chats(ticket_id) do
    Repo.all(
      from j in Job,
        where:
          j.ticket_id == ^ticket_id and j.kind == :chat and not is_nil(j.state) and
            j.status in [:pending, :running]
    )
  end

  @doc "Conversations about a ticket, newest first."
  @spec chats_for_ticket(String.t()) :: [Job.t()]
  def chats_for_ticket(ticket_id) do
    Repo.all(
      from j in Job,
        where: j.ticket_id == ^ticket_id and j.kind == :chat,
        order_by: [desc: j.inserted_at]
    )
  end

  @doc "Conversations belonging to a project, newest first. Includes its tickets' chats."
  @spec chats_for_project(String.t()) :: [Job.t()]
  def chats_for_project(project_id) do
    Repo.all(
      from j in Job,
        where: j.project_id == ^project_id and j.kind == :chat,
        order_by: [desc: j.inserted_at]
    )
  end

  @doc """
  Pending work, oldest first: jobs on active tickets, and conversations.

  The join is a left join because a project chat has no ticket, and an inner join would have
  dropped it from the queue without saying so — the conversation would sit pending for ever and
  nothing anywhere would report a problem. A chat is not filtered by a ticket's status either:
  a chat about a stuck ticket is the conversation you most want to be able to have.

  **Ahead of them, the jobs pending since before `waited_since`**, longest-waiting first: the ones
  old enough to reserve the machines they need (`docs/design/provisioning.md` § The gate). By
  insertion alone, a job made earlier and pending again only just now — a parked agent back from
  its commands — was offered before one that had waited half an hour, and took the room it was
  holding out for; and a window of ten could hold no room for it at all.
  """
  @spec pending(pos_integer(), DateTime.t() | nil) :: [Job.t()]
  def pending(limit \\ 10, waited_since \\ nil) do
    Repo.all(
      from j in Job,
        left_join: t in assoc(j, :ticket),
        # A job of a held ticket is never placed (`docs/design/workflow-grammar-v1.md` § Holding a
        # ticket); a conversation is a person talking and is not filtered, as it is not by status.
        where:
          j.status == :pending and
            (j.kind == :chat or (t.status == :active and is_nil(t.held_at))),
        # Nor one of a ticket that has never started and waits on another.
        where:
          j.kind == :chat or
            j.ticket_id not in ^Forge.Tickets.Dependencies.unstartable(),
        # `locktype = 'advisory'` is an equivalent mutant: another kind of lock with a class of 60, an
        # object of this hash and a sub-id of 2 would be a lock on an object by that oid, which the
        # suite cannot make. `objsubid` and `database` are asserted (`attachments_test.exs`).
        # **Not while an act on the ticket holds its files back** (`Forge.Attachments.hold/2`): the
        # job that act made is assigned once the files it came with are in the pool. A conversation
        # claims in the transaction that makes it pending, so it is not held.
        where:
          j.kind == :chat or
            not fragment(
              """
              EXISTS (SELECT 1 FROM pg_locks l
                      WHERE l.locktype = 'advisory' AND l.objsubid = 2
                        AND l.classid = ?::int::oid
                        AND l.database = (SELECT oid FROM pg_database WHERE datname = current_database())
                        AND l.objid = ((hashtext(?::text)::bigint + 4294967296) % 4294967296)::oid)
              """,
              ^Forge.Attachments.lock_class(),
              j.ticket_id
            ),
        order_by: ^pending_order(waited_since),
        limit: ^limit
    )
  end

  defp pending_order(nil), do: [asc: :inserted_at]

  defp pending_order(since) do
    [
      asc: dynamic([j], j.updated_at > ^since),
      asc:
        dynamic([j], fragment("CASE WHEN ? <= ? THEN ? END", j.updated_at, ^since, j.updated_at)),
      asc: :inserted_at
    ]
  end

  @doc """
  The job of the ticket's current state that is stopped on a question, or nil.

  One definition, because two things ask it and must agree: `Forge.Operator.answer/4`, which
  resumes it once no blocking question on the ticket is open, and `Forge.Conversations`, which
  refuses a chat the document holding such a question while it waits — a version without the
  block would close the question and leave this job waiting on nothing.
  """
  @spec waiting_job(Ticket.t()) :: Job.t() | nil
  # `&1.state == state` is an equivalent mutant, kept because it says which job is meant. A
  # ticket leaves a state by a transition: the engine's, once that state's job has finished; a
  # person's approval of one, which is pending only once that job has finished; or a person's
  # `Engine.choose/4`, which refuses while a job there is live, `:waiting` included. So no
  # waiting job is ever in a state other than its ticket's, and a test telling the two apart
  # would have to write a row the product cannot produce.
  def waiting_job(%Ticket{id: ticket_id, state: state}),
    do: Enum.find(for_ticket(ticket_id), &(&1.status == :waiting and &1.state == state))

  @doc "Whether a job for `state` on the ticket is pending, running, waiting or parked."
  @spec live?(String.t(), String.t()) :: boolean()
  def live?(ticket_id, state) do
    Repo.exists?(
      from j in Job,
        where:
          j.ticket_id == ^ticket_id and j.state == ^state and
            j.status in [:pending, :running, :waiting, :parked]
    )
  end

  @spec spec(Job.t()) :: Spec.t()
  def spec(%Job{spec: map}), do: Spec.from_map(map)

  # -- execution ------------------------------------------------------------------------------

  @doc """
  Assigns a pending job to a worker and tells that worker to run it. The assignment carries
  everything the job needs from the platform and nothing it can get for itself: the spec, a
  git endpoint with a token scoped to the ticket branch, the store key and token for its
  transcript, and the limits its slice is to have.

  The row is marked before the assignment goes out, not after, and the same reasoning holds
  as when the runner was in-process: a row the progress changeset refuses costs nothing, and
  marking second meant it was refused only once a billed invocation was already running. A
  worker that never gets the message is reconciled on its next join.
  """
  @spec assign(Job.t(), Worker.t()) :: {:ok, Job.t()} | {:error, term()}
  def assign(%Job{kind: :command} = job, %Worker{} = worker), do: assign_command(job, worker)

  def assign(%Job{} = job, %Worker{} = worker) do
    # A workflow job reaches its project through its ticket; a chat has a project of its own and
    # may have no ticket at all. `Tickets.get!(nil)` raises, so the nil is answered here rather
    # than by a crash in the scheduler.
    ticket = job.ticket_id && Tickets.get!(job.ticket_id)
    project = Projects.get!(job.project_id)

    # Both caps are asked here, as they were when the runner was in-process: this is still the
    # one place every billed invocation passes. A ticket over its allowance is stuck before a
    # machine is spoken to, not after.
    with :ok <- session_gate(job),
         :ok <- spend_gate(job, ticket),
         {:ok, credential} <- Credentials.for_job(job),
         {:ok, wire} <- sealed(credential, worker, job),
         {:ok, secrets} <- secrets_for(job, worker),
         {:ok, token, _row} <- Tokens.issue_for_job(job, ticket, project),
         {:ok, started} <- mark_started(job, worker, credential),
         {:ok, assignment} <- assignment_for(started, ticket, project, token),
         assignment = assignment |> Map.put("credential", wire) |> put_secrets(secrets),
         :ok <- Workers.push(worker.id, {:assign, assignment}) do
      {:ok, _worker} = Workers.busy(worker)
      :ok = Grants.mark_told(started.id)
      log_backlog(started, assignment)
      log_secrets(started, secrets)
      {:ok, started}
    else
      # Somebody else moved the row first — a conversation closed during the pass. It is theirs
      # now: putting it back to `:pending` would reopen what they ended.
      {:error, {:changed, _now}} = changed ->
        Tokens.revoke_for_job(job.id)
        changed

      # A carried start whose session is gone cannot begin, and does not begin fresh in its place:
      # the job ends in `error` with what failed, as a worker's own refusal does
      # (`docs/design/workflow-grammar-v1.md` § How a return starts).
      {:error, {:start_failed, step, why}} = failed ->
        fail(job.id, {:start_failed, step, why}, start_failed: %{"step" => step, "reason" => why})
        failed

      {:error, reason} ->
        unassign(job, reason)
    end
  end

  # **A carried start's session is looked for before anything is spent on it**: the attempt it
  # carries on from (or, for an extension, the job's own) must still have the file the store holds.
  # It can have gone since the act was taken — pruned, or packed or removed with its ticket
  # (`docs/design/storage.md` § Retention and archiving) — and a start that cannot reopen it fails
  # instead of going cold. Where the store answers anything but *here it is* for the key, the
  # session is gone, whichever way: the same lookup its door answers 409 or 410 from.
  defp session_gate(%Job{kind: :workflow} = job) do
    case carried_source(job) do
      nil ->
        :ok

      %Job{} = source ->
        if Start.session_served?(source),
          do: :ok,
          else: {:error, {:start_failed, "session", "its file is no longer kept"}}

      :gone ->
        {:error, {:start_failed, "session", "the attempt it carries on from is gone"}}
    end
  end

  defp session_gate(%Job{}), do: :ok

  # The job whose session this run is to open, when this run opens a carried start: the previous
  # attempt, or the job itself for the first run of an extension that carries it. `:gone` for an
  # attempt that no longer exists; nil for a run that opens none.
  defp carried_source(%Job{} = job) do
    cond do
      Start.required?(job) -> Repo.get(Job, job.resume_from_id) || :gone
      extension_to_carry?(job) -> job
      true -> nil
    end
  end

  # Asked before the run is opened (the gate comes first): the extension that has had no run yet.
  defp extension_to_carry?(%Job{} = job) do
    case Extensions.current(job) do
      %Extension{start: way} = extension when way in [:resume, :compact] ->
        Extensions.first_run?(extension)

      _none_or_unrecorded ->
        false
    end
  end

  # Asked once the run is open (`mark_started/3`): the run being built is the extension's first.
  defp extension_first_run?(%Job{} = job) do
    case Extensions.current(job) do
      %Extension{start: way} = extension when way in [:resume, :compact] ->
        not Extensions.later_run?(job, extension)

      _none_or_unrecorded ->
        false
    end
  end

  # Nothing is running, so the job must not sit `running` until the next boot, the run it was
  # marked with never happened, and the credential or token it would have used is no good to
  # anyone.
  defp unassign(job, reason) do
    Multi.new()
    |> Multi.update(:job, Job.progress_changeset(get!(job.id), %{status: :pending}))
    |> Runs.close(job.id, DateTime.utc_now(:second), nil, release_extension: true)
    |> Repo.transaction()
    |> case do
      {:ok, %{job: job}} -> Events.notify_credentials([job.credential_id])
      {:error, _step, _reason, _changes} -> :ok
    end

    Tokens.revoke_for_job(job.id)
    {:error, reason}
  end

  # A command carries no harness, no credential, no model, no effort and no budget
  # (`docs/design/commands.md` § An invocation is a job): no spend gate, no pick from the pool, and
  # a git token that can read and not write (§ How a command gets the code).
  defp assign_command(%Job{} = job, %Worker{} = worker) do
    ticket = Tickets.get!(job.ticket_id)
    project = Projects.get!(job.project_id)

    with {:ok, secrets} <- secrets_for(job, worker),
         {:ok, token, _row} <- Tokens.issue_for_job(job, ticket, project),
         {:ok, started} <- mark_started(job, worker, nil),
         assignment =
           started |> command_assignment(ticket, project, token) |> put_secrets(secrets),
         :ok <- Workers.push(worker.id, {:assign, assignment}) do
      {:ok, _worker} = Workers.busy(worker)
      log_secrets(started, secrets)
      {:ok, started}
    else
      {:error, {:changed, _now}} = changed ->
        Tokens.revoke_for_job(job.id)
        changed

      {:error, reason} ->
        unassign(job, reason)
    end
  end

  @doc "What the worker is told when a command is assigned. See `docs/design/worker-channel.md`."
  @spec command_assignment(Job.t(), Ticket.t(), Forge.Projects.Project.t(), String.t()) :: map()
  def command_assignment(%Job{kind: :command} = job, %Ticket{} = ticket, project, git_token) do
    log = Storage.Key.job(job.id, "log-#{job.attempt}-#{Storage.Key.nonce()}.txt")

    # The time of each line of the log, beside it (`docs/design/worker-tier.md` § Looking into a copy).
    times = Storage.Key.job(job.id, "times-#{job.attempt}-#{Storage.Key.nonce()}.txt")
    timeout = timeout_ms(job)

    %{
      "job_id" => job.id,
      "kind" => "command",
      "spec" => job.spec,
      "git" => %{
        "url" => Url.for_worker(project),
        "token" => git_token,
        "branch" => ticket.branch,
        "base" => ticket.base_commit
      },
      "store" => %{
        "log_key" => log,
        "log_token" =>
          Storage.Token.sign(:put, log,
            job: job.id,
            outlasting_ms: timeout + preparation_margin_ms()
          ),
        "times_key" => times,
        "times_token" =>
          Storage.Token.sign(:put, times,
            job: job.id,
            outlasting_ms: timeout + preparation_margin_ms()
          )
      },
      "seed" => seed(project, job),
      # Which ticket's command copy to look for and the epoch it must have been kept under
      # (`docs/design/worker-tier.md` § The command copy). The epoch the row was started with, so
      # the one the platform records and the one the worker is told cannot differ.
      "warm" => %{"ticket" => ticket.id, "epoch" => job.warm_epoch || ticket.warm_epoch},
      "slice" => %{
        "memory_max" => job.memory_max || Workers.slice_bytes(),
        "cpu_weight" => Workers.config(:cpu_weight, 100)
      },
      "wall_clock_ms" => timeout
    }
    |> Map.merge(group_outputs(job, timeout))
  end

  # **The job's secrets, resolved again**, as the credential is: the scheduler looked before it went
  # for a machine, and this is the answer that counts (`docs/design/secrets.md` § Delivery). A
  # workflow job or a command naming one deleted since goes back to pending, and the next pass
  # sticks its ticket. A conversation holds what is still set, and its run's record names what is
  # not, which its page shows (§ Conversations) — except a chat step's, which are the workflow's
  # and wait like a job's.
  defp secrets_for(%Job{secret_names: []}, _worker), do: {:ok, nil}

  defp secrets_for(%Job{} = job, worker) do
    optional? = job.kind == :chat and not Job.step?(job)

    case Secrets.resolve(job.project_id, job.secret_names) do
      {_found, [_ | _] = missing} when not optional? ->
        {:error, {:no_secret, missing}}

      {found, gone} ->
        case Secrets.for_wire(found, worker, job.id) do
          {:ok, sealed} ->
            {:ok, %{sealed: sealed, held: Secrets.held(found), gone: gone}}

          {:error, {:unreadable, names}} ->
            Logger.error(
              "secrets #{inspect(names)} cannot be decrypted on this node; set them again"
            )

            {:error, {:secrets_unreadable, names}}
        end
    end
  end

  # Only when the job names any: a job that names none sends what it always sent, so a protocol 4
  # worker reads its assignment as before (`Forge.Jobs.protocol/1`).
  defp put_secrets(assignment, nil), do: assignment

  # The spec names what the run holds and, for a conversation, what it was opened with that has
  # been deleted since — so the manifest, or a resumed conversation's continuation, tells the agent
  # exactly what is in its environment and what is not any more.
  defp put_secrets(assignment, %{sealed: sealed, held: held, gone: gone}) do
    assignment
    |> Map.put("secrets", sealed)
    |> put_in(["spec", "secrets"], Enum.map(held, & &1["name"]))
    |> put_in(["spec", "secrets_gone"], gone)
  end

  # What this run held, by id and version, and what a conversation named that is no longer set.
  # Never a value: the event log is read by every member.
  defp log_secrets(_job, nil), do: :ok

  defp log_secrets(%Job{} = job, %{held: held, gone: gone}) do
    {:ok, _event} =
      Events.append("job.secrets", :system, %{
        ticket_id: job.ticket_id,
        job_id: job.id,
        payload: %{"held" => held, "gone" => gone}
      })

    :ok
  end

  # A credential whose secret this node cannot open — a rotated `secret_key_base` — is one no job
  # can run on, and it is said once per attempt rather than crashing the pass
  # (`Forge.Provisioning.Vault` records the same cost for provider credentials).
  defp sealed(credential, worker, job) do
    case Credentials.for_wire(credential, worker, job.id) do
      {:ok, wire} ->
        {:ok, wire}

      {:error, :unreadable} ->
        Logger.error("credential #{credential.id} cannot be decrypted on this node; add it again")
        {:error, {:credential_unreadable, credential.id}}
    end
  end

  @doc """
  The harness a job runs, and so the harness its credential has to be for: the one it was made
  with (`resolve_harness/2`), `claude_code` for a row made before the column existed, and none for
  a command (`docs/design/credentials.md` § What a worker offers now).
  """
  @spec harness(Job.t()) :: String.t() | nil
  def harness(%Job{kind: :command}), do: nil
  def harness(%Job{harness: harness}) when is_binary(harness), do: harness
  def harness(%Job{}), do: ForgeCore.Harness.default()

  @doc """
  The harness a new job in `project_id` runs: the one asked for (its state's, or the one a
  conversation was opened with), else the project's, else Claude Code. A project naming nothing,
  and a workflow naming nothing, behave exactly as before.
  """
  @spec resolve_harness(String.t() | nil, String.t() | nil) :: String.t()
  def resolve_harness(asked, project_id) do
    asked || project_harness(project_id) || ForgeCore.Harness.default()
  end

  defp project_harness(nil), do: nil

  defp project_harness(project_id) do
    Repo.one(from p in Projects.Project, where: p.id == ^project_id, select: p.harness)
  end

  @doc """
  The worker protocol a job needs, or 0 for any.

  - **A workflow job needs protocol 3**, and so would a conversation but for its own floor below.
    Its questions are a headline and a sentence, and the release that composes its prompt and
    corrects its outputs is what teaches and checks that. A release from before it teaches
    `options: [a, b]` and `default:`, which this platform's parser refuses when it records the
    document — so the job's result could never be recorded, and a chat's question would reach the
    page as prose (`docs/design/job-prompt.md` § Output format).
  - **A command needs protocol 2**, which commands and groups of files arrived in: a release from
    before them would run a command's spec as an agent job's (`docs/design/commands.md`
    § Worker pools). Its output is a script's, not an agent's, so the questions change asks
    nothing more of it.
  - **An integrating job needs protocol 5**: a release from before it neither fetches the default
    branch nor keeps the merge through its squash, and would push a resolution whose next check
    finds the same conflict (`docs/design/worker-channel.md` § Versions).
  - **A job that names a secret needs protocol 6**, whatever its kind: a release from before it
    ignores the assignment's `secrets` and would run the job without them, where it should not
    run at all (`docs/design/secrets.md` § Delivery). A job that names none asks nothing more.
  - **A job whose state declares a presentation or an optional output needs protocol 7**: the
    worker is what composes the manifest, collects `out/` and decides the outcome, and a release
    from before these does all three wrong. It strips no marker, so it names
    `out/presentation.md!` in the manifest and collects the file under that name, which the
    platform then records as an approvable *document*; and its manifest says every declared
    document is required, because the note that says otherwise is new with this, so it nags for
    an optional one the agent skipped and ends the job `error` on a state with no `error` edge
    (`docs/design/worker-channel.md` § Versions). A state that declares neither asks nothing more.
  - **Every job needs protocol 14**, commands included: the worker clones, resets and pushes with Git
    LFS, and one from before checks out pointer stubs and says nothing
    (`docs/design/worker-channel.md` § Protocol 14).
  - **A job a person extended needs protocol 12**: the extension is what the reopened run's prompt
    opens with, and a release from before it resumes the session with no word of the note or of why
    there is more room (`docs/design/worker-channel.md` § Protocol 12). Every other job asks nothing
    more.
  - **A conversation needs protocol 15**: the worker holds its messages while a turn runs and says
    each was delivered when it writes it, and interrupts a queued message only while it still holds
    it. A worker from before 15 leaves queueing to the harness, which answers a message sent while a
    tool runs inside the turn running and echoes it late, so the *queued* a person reads and the
    button on it would be wrong (`docs/design/worker-channel.md` § Protocol 15).
  - **A conversation needs protocol 8**: it is now told the default branch, and a release from
    before 8 acts on that without being able to squash a merge that is still open — the turn dies
    on `reset --soft` and every turn after it does too, which is a trap a chat could not reach
    while nothing told it the branch (ticket 11, `docs/design/worker-channel.md` § Versions).
  - **A workflow job and a conversation need protocol 21**, which configures forge's MCP server for
    their harness (`docs/design/worker-channel.md` § Protocol 21): a release from before it starts the
    job with no way to read the project's past, and the prompt tells the agent it is there. A command
    has no MCP and asks nothing more.
  - **A chat step needs protocol 10**: the spec's `step` is the contract the worker renders into
    the manifest, and an older worker drops the field and tells the agent there is nothing to
    write (`docs/design/worker-channel.md` § Versions).
  - **A job that needs Windows needs protocol 20**, and so does a command whose spec carries
    `script_base64`: only a worker of 20 reports an operating system at all (so no older worker is
    ever a Windows machine, and the gate's `os` match already keeps this job off it), and one that
    drops `script_base64` would run a command with no script (`docs/design/worker-channel.md`
    § Protocol 20). A Linux job with a text script asks nothing more.
  - **A workflow job, or a chat step, that arrived by a jump needs protocol 12**: an older worker
    renders the arrival as a person's transition, and an integrating job's manifest as one a
    conflict sent (`docs/design/worker-channel.md` § Protocol 12). A ticket chat is not gated: its
    `jumps` are one a worker may drop.
  """
  @spec protocol(Job.t()) :: non_neg_integer()
  def protocol(%Job{} = job), do: job |> protocol_needs() |> Keyword.values() |> Enum.max()

  @doc """
  The protocol a worker must speak to count a run's tokens as it goes, which every job of every
  kind needs (`docs/design/worker-channel.md` § Versions). A machine below it takes no job at all.
  """
  @spec usage_protocol() :: pos_integer()
  def usage_protocol, do: @usage_protocol

  @doc """
  What `protocol/1` is the largest of, by reason. The maximum hides which reason set it, and a
  newer reason is always the larger: a test of an older one would otherwise pass whatever it did.
  """
  @spec protocol_needs(Job.t()) :: [{atom(), non_neg_integer()}]
  def protocol_needs(%Job{} = job),
    do: [
      kind: kind_protocol(job),
      secrets: secrets_protocol(job),
      outputs: outputs_protocol(job),
      mcp: mcp_protocol(job),
      attachments: attachments_protocol(job),
      lfs: @lfs_protocol,
      chat: chat_protocol(job),
      pages: pages_protocol(job),
      lease: lease_protocol(job),
      jump: jump_protocol(job),
      extension: extension_protocol(job),
      start: start_protocol(job),
      os: os_protocol(job),
      script: script_protocol(job),
      usage: @usage_protocol
    ]

  # Fresh starts and every job that carries nothing run on the protocol they always did: the gate
  # is the way an attempt begins, so a ticket whose workflow never says `resume` or `compact` and
  # whose agent states always start fresh stays on the minimum. An attempt that carries a session
  # on, and a job with an extension that recorded a start, need 22 for every run it makes — a later
  # run resumes the session the first one left, which a machine below 22 would also not know how
  # to refuse to start cold.
  defp start_protocol(%Job{kind: :workflow, start: way}) when way in [:resume, :compact],
    do: @start_protocol

  defp start_protocol(%Job{kind: :workflow, id: id}),
    do:
      if(Repo.exists?(from e in Extension, where: e.job_id == ^id and not is_nil(e.start)),
        do: @start_protocol,
        else: 0
      )

  defp start_protocol(%Job{}), do: 0

  defp os_protocol(%Job{os: :windows}), do: @windows_protocol
  defp os_protocol(%Job{}), do: 0

  defp script_protocol(%Job{kind: :command, spec: %{"command" => %{"script_base64" => script}}})
       when is_binary(script),
       do: @windows_protocol

  defp script_protocol(%Job{}), do: 0

  defp chat_protocol(%Job{kind: :chat}), do: @chat_protocol
  defp chat_protocol(%Job{}), do: 0

  defp jump_protocol(%Job{kind: :workflow} = job),
    do: if(jumped?(spec(job).entered), do: @jump_protocol, else: 0)

  # A chat step entered by a jump renders the same arrival from its contract's `entered` on a
  # return to the step (`ForgeCore.Prompt`'s `step_arrival/1`, from the second visit), so it is
  # gated as a workflow job is — on every visit, since what it is entered by does not change; a
  # conversation a person opened about the ticket has no arrival.
  #
  # **`Job.step?(chat) and` is an equivalent mutant**: `step_entered/1` is nil for a conversation
  # that is not a step (it has no `chat.opened` step), and `jumped?(nil)` is false.
  defp jump_protocol(%Job{kind: :chat} = chat),
    do: if(Job.step?(chat) and jumped?(step_entered(chat)), do: @jump_protocol, else: 0)

  defp jump_protocol(%Job{}), do: 0

  defp jumped?(%{"jump" => true}), do: true
  defp jumped?(_entered), do: false

  defp extension_protocol(%Job{kind: :workflow, id: id}),
    do:
      if(Repo.exists?(from e in Extension, where: e.job_id == ^id),
        do: @extension_protocol,
        else: 0
      )

  defp extension_protocol(%Job{}), do: 0

  defp mcp_protocol(%Job{kind: kind}) when kind in [:workflow, :chat], do: @mcp_protocol
  defp mcp_protocol(%Job{}), do: 0

  # Not only the jobs whose pool has a file in it now: it can have one by the time the run starts,
  # and a worker that dropped it would run on without a word.
  defp attachments_protocol(%Job{kind: kind}) when kind in [:workflow, :chat],
    do: @attachments_protocol

  defp attachments_protocol(%Job{}), do: 0

  # Every workflow job and chat pushes with a lease and reports a branch that moved under it: an
  # older worker would force-push over what someone else pushed (`docs/design/worker-channel.md`
  # § Protocol 17).
  defp lease_protocol(%Job{kind: kind}) when kind in [:workflow, :chat], do: @lease_protocol
  defp lease_protocol(%Job{}), do: 0

  # Every workflow job and chat, as attachments: a ticket can gain a page after the job is
  # scheduled, and a worker that dropped it would run on without a word. A command stays where it
  # was (`docs/design/worker-channel.md` § Protocol 16).
  defp pages_protocol(%Job{kind: kind}) when kind in [:workflow, :chat], do: @pages_protocol
  defp pages_protocol(%Job{}), do: 0

  defp secrets_protocol(%Job{secret_names: [_ | _]}), do: @secrets_protocol
  defp secrets_protocol(%Job{}), do: 0

  # Read from the stored spec rather than the workflow, as the integrating clause is: the spec is
  # what the worker is handed, and a workflow edited since cannot change what this job needs.
  defp outputs_protocol(%Job{kind: :workflow} = job) do
    spec = spec(job)

    if spec.optional != [] or Enum.any?(spec.produces, &Workflow.presentation?/1),
      do: @optional_outputs_protocol,
      else: 0
  end

  defp outputs_protocol(%Job{}), do: 0

  defp kind_protocol(%Job{kind: :command}), do: @commands_protocol

  defp kind_protocol(%Job{kind: :workflow} = job) do
    if spec(job).integration, do: @integration_protocol, else: @questions_protocol
  end

  defp kind_protocol(%Job{kind: :chat} = chat),
    do: if(Job.step?(chat), do: @step_protocol, else: @merge_protocol)

  defp kind_protocol(%Job{}), do: 0

  @doc "How many of `parent_id`'s invocations of `command` are running now."
  @spec running_commands(String.t(), String.t()) :: non_neg_integer()
  def running_commands(parent_id, command) do
    Repo.one(
      from j in Job,
        where:
          j.parent_job_id == ^parent_id and j.kind == :command and j.status == :running and
            fragment("?->'command'->>'name'", j.spec) == ^command,
        select: count()
    )
  end

  # The backlog is the one thing a job is handed that varies and is not an artifact version, so
  # "what was this built on?" is answered by the hash rather than by a manifest entry: the snapshot
  # is reproducible from the log, which is what keeps `docs/decisions.md`'s promise intact for it.
  # (The changelog is handed over too, but it is the release's, fixed by the version that ran it.)
  defp log_backlog(%Job{} = job, %{"backlog" => %{} = backlog}) do
    Events.append("job.backlog", :system, %{
      ticket_id: job.ticket_id,
      job_id: job.id,
      payload: %{
        "hash" => backlog["hash"],
        "tickets" => length(backlog["tickets"] || []),
        "proposals" => length(backlog["proposals"] || [])
      }
    })

    :ok
  end

  defp log_backlog(%Job{}, _assignment), do: :ok

  @doc "What the worker is told when a job is assigned. See `docs/design/worker-channel.md`."
  @spec assignment(Job.t(), Ticket.t() | nil, Forge.Projects.Project.t(), String.t()) :: map()
  def assignment(%Job{} = job, ticket, project, git_token) do
    {:ok, assignment} = assignment_for(job, ticket, project, git_token)
    assignment
  end

  # The same, answering `{:error, _}` where the `changeset` input's diff could not be taken, which
  # `assign/2` answers like its other refusals. `assignment/4` is the form that crashes instead, for
  # a caller that has no refusal to make.
  defp assignment_for(%Job{} = job, ticket, project, git_token) do
    # Per assignment, not per job: a resumed run uploads its own transcript, and the store
    # refuses to overwrite one that is already there.
    transcript = Storage.Key.job(job.id, "transcript-#{job.attempt}-#{Storage.Key.nonce()}.jsonl")

    # Once, so that the limit the worker enforces, the one the manifest prints and the lifetimes
    # of the tokens below are one number (`timeout_ms/1`).
    timeout = timeout_ms(job)

    # Read once: the manifest the agent is told and the files the worker fetches are the same
    # pool, whatever is claimed or withdrawn while this is built (`Forge.Attachments.pool/1`).
    files = Attachments.pool(Conversations.pool(job))

    with {:ok, spec} <- job |> runtime_spec(ticket, files, timeout) |> with_diff(project) do
      %{
        "job_id" => job.id,
        "kind" => Atom.to_string(job.kind),
        # Which driver runs it; nil for a command, which has none. A worker from before a job had a
        # harness reads no such key, and runs its own.
        "harness" => harness(job),
        "spec" => spec |> Spec.to_json() |> Jason.decode!(),
        "git" =>
          %{
            "url" => Url.for_worker(project),
            "token" => git_token,
            "branch" => branch(job, ticket),
            "base" => ticket && ticket.base_commit
          }
          |> put_default_branch(job, project),
        "store" =>
          %{
            "transcript_key" => transcript,
            # Used when the job stops, not when it starts, so it lives as long as the job may: its
            # preparation and then its whole clock, which the worker starts only once the clone and
            # the seed are ready (`docs/design/storage.md` § Serving) — and no longer than the job:
            # it names it, and is refused once the job has ended.
            "transcript_token" =>
              Storage.Token.sign(:put, transcript,
                job: job.id,
                outlasting_ms: timeout + preparation_margin_ms()
              )
          }
          |> Map.merge(session_upload(job, timeout)),
        # The files people attached, with a token to fetch each: the pool as it stands now, so a run
        # that waited is handed what was attached while it did (`docs/design/attachments.md`
        # § Delivery). A command has none (`command_assignment/4`).
        "attachments" => Attachments.deliveries(files, job.id, preparation_margin_ms()),
        # Every job, workflow and chat alike, with no grammar key: an unread file costs nothing
        # (`docs/design/ticket-proposals.md` § Reading the backlog).
        "backlog" => Backlog.compose(project),
        # The same text for every project, so a job sees nothing of another's. It is sent rather than
        # compiled into the worker so that it matches the platform that assigns it
        # (`docs/design/changelog.md` § Delivery).
        "changelog" => Forge.Changelog.text(),
        "seed" => seed(project, job),
        # The job's own figures, from the row it was admitted with, rather than one number for
        # every job (`docs/design/provisioning.md` § What a job asks for). `cpu_weight` stays a
        # constant and is not `cores`: the slice gets a proportional *share*, never a quota, so a
        # command with the machine to itself uses all of it — `cores` is what the gate reserved,
        # which is a different question from what the unit is allowed to run at.
        "slice" => %{
          "memory_max" => job.memory_max || Workers.slice_bytes(),
          "cpu_weight" => Workers.config(:cpu_weight, 100)
        },
        # The wire's name for the run's time limit, unchanged so that no worker protocol is bumped.
        "wall_clock_ms" => timeout
      }
      |> Map.merge(resume_keys(job))
      |> Map.merge(chat_assignment(job))
      |> Map.merge(command_logs(job))
      |> Map.merge(group_outputs(job, timeout))
      |> then(&{:ok, &1})
    end
  end

  # **The `changeset` input's diff, taken now**, from the commit and the base its stored input names
  # (`input/4`). Made valid text first (`ForgeCore.Document.printable/1`, as a log is): the spec goes out as
  # JSON, which raw bytes would raise in, at hand-out instead of at creation — the site ticket 112
  # names, moved. An input that holds its content already (a row made before the diff was left out)
  # is handed as stored. A diff git refuses is an error `assign/2` answers as it does its other refusals.
  defp with_diff(%Spec{inputs: inputs} = spec, project) do
    repo_path = Projects.repo_path(project)

    Enum.reduce_while(inputs, {:ok, []}, fn
      %Input{name: "changeset", content: nil, base: base} = input, {:ok, done}
      when is_binary(base) ->
        case Git.diff(repo_path, base, input.version) do
          {:ok, diff} -> {:cont, {:ok, [%{input | content: Document.printable(diff)} | done]}}
          {:error, reason} -> {:halt, {:error, {:changeset_diff, reason}}}
        end

      input, {:ok, done} ->
        {:cont, {:ok, [input | done]}}
    end)
    |> case do
      {:ok, done} -> {:ok, %{spec | inputs: Enum.reverse(done)}}
      {:error, _reason} = error -> error
    end
  end

  # Where the run's harness session goes, one file per upload under a prefix of its own — a
  # conversation uploads after every turn — with a token that lives as long as the run may
  # (`docs/design/claude-code-events.md` § Resume). A command has no harness, and its
  # assignment is `command_assignment/4`'s, which asks for none.
  defp session_upload(%Job{} = job, timeout) do
    prefix = session_prefix(job.id) <> Storage.Key.nonce() <> "/"

    %{
      "session_prefix" => prefix,
      "session_token" =>
        Storage.Token.sign_prefix(prefix,
          job: job.id,
          outlasting_ms: timeout + preparation_margin_ms()
        )
    }
  end

  # What this run resumes, if anything: `resume_session`, whether to fork it, and the session file
  # to put back, with a token to fetch it that lives the preparation margin, as a command log's
  # does. `resume_session` is always a key of the assignment, nil when there is nothing to resume.
  defp resume_keys(job) do
    case resume_source(job) do
      {id, blob, fork} ->
        %{"resume_session" => id, "fork_session" => fork}
        |> Map.merge(session_ref(id, blob, job.id))
        |> put_required(job)

      nil ->
        %{"resume_session" => nil}
    end
  end

  # **A run that opens a carried start must reopen the session or fail**, and never start cold
  # (`docs/design/workflow-grammar-v1.md` § How a return starts): the key tells the worker to refuse.
  # Any other run of the job keeps what it has always done.
  defp put_required(keys, %Job{kind: :workflow} = job) do
    if Start.required?(job) or extension_first_run?(job),
      do: Map.put(keys, "session_required", true),
      else: keys
  end

  defp put_required(keys, %Job{}), do: keys

  defp session_ref(id, %{"key" => key} = blob, job_id) do
    %{
      "session" => %{
        "key" => key,
        "token" =>
          Storage.Token.sign(:get, key, job: job_id, outlasting_ms: preparation_margin_ms()),
        "id" => id,
        "version" => blob["version"],
        # What the worker reported the session had spent when it uploaded the file. **A worker
        # that reads Claude Code's `cost-state` from the file itself ignores it**: the
        # file is what the harness carries from, and this figure is the total of a process that
        # may still have been running when the file was copied. An older worker took it off the
        # next run's total, and still does. Nil on a session recorded before this was kept.
        "cost_usd" => blob["cost_usd"]
      }
    }
  end

  defp session_ref(_id, _none, _job_id), do: %{}

  @doc """
  The session a run of `job` resumes, as `{session_id, session_blob, fork?}`, or nil
  (`docs/design/claude-code-events.md` § Resume):

  - a job's own session, when it has one — a resume after a question, a park, a rate limit;
  - otherwise the previous attempt's, forked, when the job begins by carrying it on — resuming or
    compacting it (`jobs.resume_from_id`, `jobs.start`);
  - a conversation's own, forked, and only when a file was carried: a reopen is a new process
    whose turns are numbered from one again, and nothing re-queues a conversation whose resume
    finds nothing, so it never resumes on the chance the machine holds the session.
  """
  @spec resume_source(Job.t()) :: {String.t(), map() | nil, boolean()} | nil
  def resume_source(%Job{kind: :chat, harness_session_id: id, session_blob: %{} = blob})
      when is_binary(id),
      do: {id, blob, true}

  def resume_source(%Job{kind: :chat}), do: nil

  def resume_source(%Job{harness_session_id: id, session_blob: blob}) when is_binary(id),
    do: {id, blob, false}

  # A carried start names the attempt it carries on from, which had a session when it was decided
  # (`Forge.Jobs.Start.decide/2`). Gone since, nothing is resumed here and `session_gate/1` has
  # already failed the job; the nil is for a caller that asks without assigning.
  def resume_source(%Job{resume_from_id: from}) when is_binary(from) do
    case Repo.get(Job, from) do
      %Job{harness_session_id: id, session_blob: %{} = blob} when is_binary(id) ->
        {id, blob, true}

      _gone ->
        nil
    end
  end

  def resume_source(%Job{}), do: nil

  # Where a job's groups of files go, for a job that declares one (`Forge.Jobs.Blobs`). Uploaded
  # when the job stops, so the token lives as long as a transcript's does.
  defp group_outputs(%Job{kind: :chat} = job, timeout),
    do:
      Blobs.outputs(
        job,
        %Spec{job_id: job.id, branch: "", produces: []},
        timeout + preparation_margin_ms()
      )

  defp group_outputs(%Job{} = job, timeout),
    do: Blobs.outputs(job, spec(job), timeout + preparation_margin_ms())

  # A resume after commands is handed each command's log, by key and a `get` token, to fetch into
  # `$FORGE_JOB/commands/` before it starts (`docs/design/job-prompt.md` § Commands), and so is a
  # job entered from a command state, on every run (§ How the job arrived). Spent while the
  # worktree is prepared, so it lives the preparation margin and not the clock.
  defp command_logs(%Job{kind: :workflow} = job) do
    {_results, own} = Commands.results(job)
    {_entered, entered} = Commands.entered(job)

    case entered ++ own do
      [] ->
        %{}

      logs ->
        %{
          "commands" =>
            Enum.map(logs, fn %{file: file, key: key} ->
              %{
                "file" => file,
                "key" => key,
                "token" =>
                  Storage.Token.sign(:get, key,
                    job: job.id,
                    outlasting_ms: preparation_margin_ms()
                  )
              }
            end)
        }
    end
  end

  defp command_logs(%Job{}), do: %{}

  @doc """
  How long one run of `job` may take once assigned: a workflow job's `timeout` (the extension's,
  when a person gave it one), a conversation's day, a command's own `timeout`.

  **The one number the run's limit comes from.** The worker is told it (`wall_clock_ms` in the
  assignment, the wire's old name for it), the manifest prints it, and every token and claim sized
  to the run is sized by it, so what the manifest says and what the worker enforces cannot differ.
  The platform sizes the credentials it hands out by it because a credential that lapses before
  the job does fails the job's last act rather than its first.
  """
  @spec timeout_ms(Job.t()) :: pos_integer()
  def timeout_ms(%Job{kind: :workflow} = job) do
    case Extensions.current(job) do
      %Extension{timeout_ms: ms} -> ms
      nil -> own_timeout_ms(job)
    end
  end

  def timeout_ms(%Job{} = job), do: own_timeout_ms(job)

  @doc """
  The time limit the job was made with, an extension left aside: what the state's own run gets, and
  what an extended run gets where its time box was left empty. A conversation's is the node's day;
  a command's is its own `timeout`. A workflow job made before the limit was kept in its spec runs
  on the engine's default, as one that names none does.
  """
  @spec own_timeout_ms(Job.t()) :: pos_integer()
  def own_timeout_ms(%Job{kind: :chat}), do: config(:chat_wall_clock_ms, :timer.hours(24))

  # A command's own timeout, which the worker enforces; the credentials it is handed are sized to
  # it the way an agent job's are sized to its limit.
  def own_timeout_ms(%Job{kind: :command, spec: %{"command" => %{"timeout_ms" => ms}}})
      when is_integer(ms),
      do: ms

  def own_timeout_ms(%Job{spec: %{"budget" => %{"timeout_ms" => ms}}}) when is_integer(ms),
    do: ms

  def own_timeout_ms(%Job{}), do: Workflow.default_timeout_ms()

  @doc """
  Whether the store tokens minted for the job have ended (`Forge.Storage.Token`, `docs/design/
  storage.md` § Serving): the platform has recorded the job as finished, or there is no such job.

  **A cancelled job's tokens outlive its end by the store's ordinary lifetime.** Cancelling
  finishes the job and closes its run before the machine has stopped: the worker kills the harness,
  uploads what it has and only then reports (`ForgeWorker.Link.finish/7`). Every other ending is
  the worker's own report, which it sends after its uploads, so a token needs no grace after it —
  and a job that parks or stops on a question has not ended.
  """
  @spec tokens_ended?(String.t()) :: boolean()
  def tokens_ended?(job_id) when is_binary(job_id) do
    case Repo.one(
           from j in Job, where: j.id == ^job_id, select: {j.status, j.outcome, j.finished_at}
         ) do
      nil -> true
      {:finished, :cancelled, %DateTime{} = at} -> grace_over?(at)
      {:finished, _outcome, _finished_at} -> true
      {_status, _outcome, _finished_at} -> false
    end
  end

  # The store's ordinary lifetime, which is what a token with no `outlasting_ms` is good for.
  defp grace_over?(finished_at),
    do:
      DateTime.diff(DateTime.utc_now(), finished_at, :second) >=
        Storage.config(:token_max_age, 900)

  @doc """
  How long a job may spend being prepared — cloned, its seed fetched and unpacked — before the
  worker starts its clock. A store token minted at assignment and spent after that has to
  outlive it as well: the transcript's `put`, and a conversation's history
  (`docs/design/storage.md` § Serving).
  """
  @spec preparation_margin_ms() :: non_neg_integer()
  # The hour here is an equivalent mutant: `config/config.exs` sets the key for every
  # environment, so this default is never read. It matches config so that a node that dropped
  # the key would get the same answer rather than a token that lapses mid-preparation.
  def preparation_margin_ms, do: config(:preparation_margin_ms, :timer.hours(1))

  # What only a conversation carries. `max_tokens` is what is left of the day, in weighted tokens,
  # which the worker counts a turn's calls against and stops the process past: a chat has no budget
  # to take from a state, and the daily cap is the only one there is
  # (`docs/design/conversations.md` § Spend).
  defp chat_assignment(%Job{kind: :chat} = job) do
    %{
      "idle_ms" => config(:chat_idle_ms, :timer.minutes(30)),
      "max_tokens" => remaining_today(),
      # What already ran on this ticket. Metadata inline because it is small; transcripts as a
      # key and a token, because they are not (`Conversations.history/2`).
      "history" => job.ticket_id |> ticket_of() |> Conversations.history(job.id)
    }
  end

  defp chat_assignment(%Job{}), do: %{}

  defp ticket_of(nil), do: nil
  defp ticket_of(ticket_id), do: Tickets.get!(ticket_id)

  defp remaining_today do
    case Spend.day_remaining() do
      :unlimited -> nil
      remaining -> remaining
    end
  end

  # A conversation's branch is its own, never the ticket's: a chat writing the ticket's ref would
  # race the jobs that own it and muddy what the changeset means (§ Commits).
  defp branch(%Job{kind: :chat} = job, _ticket), do: chat_branch(job)
  defp branch(%Job{}, %Ticket{} = ticket), do: ticket.branch

  @doc "The branch a conversation's work goes to."
  @spec chat_branch(Job.t()) :: String.t()
  def chat_branch(%Job{id: id}), do: "chat/" <> id

  # The warm starting point the worker snapshots this job's worktree from, with a token to
  # fetch it. A project nobody has published a seed for gets nil and the worker clones, which
  # is slow rather than wrong (`docs/design/worker-tier.md` § Volumes and the seed).
  #
  # The token is minted per assignment like every other one the worker holds: a machine that
  # already has this seed never spends it, and one that does not is fetching within minutes.
  defp seed(%{seed_id: seed_id, name: name}, %Job{id: job_id}) when is_binary(seed_id) do
    key = Storage.Key.seed(name, seed_id)
    %{"key" => key, "token" => Storage.Token.sign(:get, key, job: job_id)}
  end

  defp seed(_project, _job), do: nil

  # Every billed invocation passes through `assign/2`, so this is where both caps are asked
  # rather than in the scheduler alone. A ticket over its own
  # allowance is stuck, which also takes it out of `pending/2` and stops the scheduler retrying it
  # every tick; the daily cap only pauses, and the ticket stays active and out of the queue.
  # A conversation has no ticket allowance and no workflow to take one from: the note says the
  # daily cap is its only ceiling, and this is where that is true rather than merely intended.
  # The harness is also given what is left of the day as its ceiling (`chat_assignment/1`), but
  # read once, at assignment, and never refreshed: spend by other jobs during the conversation
  # does not lower it, so the node's pause is the backstop (`docs/design/conversations.md`
  # § Spend).
  #
  # **A pause writes nothing here.** It used to append a `spend.paused` event, and this runs on
  # every scheduling pass for every pending job a worker was found for, so a paused node wrote
  # one per job every two seconds until midnight. The scheduler records it as the job's wait
  # reason instead, once per change (`record_wait/3`, `docs/design/provisioning.md` § The gate).
  defp spend_gate(%Job{kind: :chat}, _ticket) do
    case Spend.day_gate() do
      :ok -> :ok
      {:pause, _reason} -> {:error, {:spend_paused, :day}}
    end
  end

  defp spend_gate(_job, %Ticket{} = ticket), do: spend_gate(ticket)

  defp spend_gate(%Ticket{} = ticket) do
    case Spend.gate(ticket, Tickets.workflow(ticket)) do
      :ok ->
        :ok

      {:stick, reason} ->
        Engine.stick(ticket, reason)
        {:error, {:spend_exhausted, :ticket}}

      {:pause, _reason} ->
        {:error, {:spend_paused, :day}}
    end
  end

  # A step's first start, with nothing said yet, is the platform's kickoff
  # (`docs/design/conversations.md` § A conversation that is a step); the state's prompt is in the
  # manifest, so a reopened conversation has it too.
  defp begin_step(%Spec{prompt: nil, replay: nil} = spec),
    do: %{spec | prompt: Conversations.step_kickoff()}

  defp begin_step(%Spec{} = spec), do: spec

  defp step_of(%Job{} = job, %Ticket{} = ticket) do
    with {:ok, workflow} <- Tickets.parsed_workflow(ticket),
         %{} = contract <-
           step_contract(workflow, job.state, job.attempt, step_entered(job)) do
      Map.put(contract, "prompt", step_prompt(ticket, Workflow.state(workflow, job.state)))
    else
      _broken -> nil
    end
  end

  # The step's `env`, carried in the spec as a job's is: the worker's conversation process starts
  # its harness through the same runner, which enters the devshell when the spec names one.
  defp step_env(%Job{state: state}, %Ticket{} = ticket) do
    with {:ok, workflow} <- Tickets.parsed_workflow(ticket),
         %State{env: env} <- Workflow.state(workflow, state),
         do: env,
         else: (_ -> nil)
  end

  defp step_entered(%Job{id: id}) do
    case Conversations.opened_step(id) do
      %{"entered" => entered} -> entered
      _none -> nil
    end
  end

  defp step_prompt(%Ticket{} = ticket, %State{prompt: prompt}) do
    repo_path = ticket.project_id |> Projects.get!() |> Projects.repo_path()

    case read_prompt(repo_path, ticket.workflow_commit, prompt) do
      {:ok, text} -> text
      {:error, _reason} -> ""
    end
  end

  # A state's prompt as the spec carries it: a prompt is a file in the repository and need not be
  # text, and one that is not would otherwise fail the query that looks for an earlier job with
  # the same prompt, or the encode of the spec, and with it every move into the state.
  defp read_prompt(repo_path, workflow_commit, prompt) do
    with {:ok, text} <- Git.show(repo_path, workflow_commit, ".forge/" <> prompt),
         do: {:ok, Document.printable(text)}
  end

  # The stored spec never changes; answers given since are appended at run time, the keys already
  # answered are passed so the worker does not wait on them again, and the cost budget is lowered
  # to whatever cap binds first. That last one is what stops a runaway job mid-flight: the figure
  # reaches the harness as its own budget, and the harness stops itself.
  # A conversation's spec is synthesised at assignment and never stored — the precedent is right
  # below, where a workflow job's assignment spec is already not the row's. What it carries is
  # what a chat actually has: where its work goes, and the context it was opened with.
  defp runtime_spec(%Job{kind: :chat} = job, ticket, files, _timeout) do
    # Read from the log rather than stored on the row, because the log is already the
    # conversation (§ Shape) and a copy on the row would be a second one. A prompt of nil is a
    # reopen with nothing to answer, which the worker holds for the person's next message.
    opening = Conversations.opening(job.id)

    spec = %Spec{
      job_id: job.id,
      kind: :chat,
      branch: chat_branch(job),
      ticket: ticket && %{number: ticket.number, title: ticket.title},
      commit: ticket && ticket.base_commit,
      base: ticket && ticket.base_commit,
      outside: if(ticket, do: outside_of(ticket.id), else: []),
      attachments: Attachments.manifest(Conversations.pool(job), files),
      pages: Pages.manifest(Pages.scope_of_job(job)),
      prompt: opening.prompt,
      replay: opening.replay,
      inputs: chat_inputs(job, ticket),
      preamble_hash: ForgeCore.Prompt.chat_preamble_hash(),
      env: if(Job.step?(job), do: step_env(job, ticket)),
      model: model_for(job),
      effort: effort_for(job),
      produces: [],
      outcomes: [],
      moving: if(Job.step?(job), do: nil, else: moving(ticket)),
      step: if(Job.step?(job), do: step_of(job, ticket))
    }

    spec = spec |> put_access(job) |> put_workflow_edits(ticket)

    spec = if Job.step?(job), do: begin_step(spec), else: spec

    :ok = Spec.validate(spec)
    spec
  end

  defp runtime_spec(%Job{} = job, %Ticket{id: ticket_id} = ticket, files, timeout) do
    # The model and the effort are resolved here rather than frozen into the stored spec at
    # creation. The spec carries what the *state* declared, which is pinned with the workflow and
    # right to keep; the project's defaults are not pinned, and a job created a week before it ran
    # should use the project's answers now rather than the ones it had then.
    stored = spec(job)

    # **The run's limit is always set here**, from the one number the worker is told
    # (`timeout_ms/1`), so a spec stored before the key existed still prints one and an extended
    # run prints the extension's. The stored spec is not touched.
    spec = %{
      stored
      | answered_keys: Artifacts.answered_keys(ticket_id),
        model: model_for(job),
        effort: effort_for(job),
        budget: Map.put(stored.budget, :timeout_ms, timeout)
    }

    spec =
      spec
      |> put_extension(job)
      |> put_start(job)
      |> lower_budget(job, ticket)
      |> put_access(job)
      |> put_workflow_edits(ticket)

    {results, _logs} = Commands.results(job)
    {entered, _logs} = Commands.entered(job)

    spec = %{
      spec
      | may_invoke: Commands.remaining(job, spec.may_invoke),
        command_results: results,
        entered_commands: entered,
        previous_changeset: previous_changeset(job, spec),
        attachments: Attachments.manifest({:ticket, ticket_id}, files),
        pages: Pages.manifest({:ticket, ticket_id}),
        base: ticket.base_commit,
        outside: outside_of(ticket_id),
        integration: integration_now(spec.integration, spec.entered, ticket)
    }

    case Artifacts.latest(ticket_id, Workflow.answers_artifact()) do
      nil ->
        spec

      version ->
        answers = %Input{
          name: Workflow.answers_artifact(),
          version: version.version,
          content: version.content
        }

        %{spec | inputs: spec.inputs ++ [answers]}
    end
  end

  # **Whether the ticket may change its own workflow**, read at assignment and never stored: the
  # switch is a person's to turn between a job's creation and its start, and the run is told what is
  # so now (`docs/design/own-workflow.md` § What a job is told). A conversation of no ticket is told
  # nothing, which reads as off.
  defp put_workflow_edits(%Spec{} = spec, %Ticket{workflow_edits: on, branch: branch}),
    do: %{spec | workflow_edits: %{"on" => on == true, "branch" => branch}}

  defp put_workflow_edits(%Spec{} = spec, nil), do: spec

  # **What the run is told it can reach in forge**, and how its request was decided: filled at
  # assignment from the grant in force and the request a person decided that no run has been told of
  # (`Grants.decision_for_spec/1`), never stored (`docs/design/tokens.md` § A job's access). A command is given neither.
  defp put_access(%Spec{} = spec, %Job{} = job) do
    project = Projects.get!(job.project_id)
    grant = Grants.in_force(job)

    decision =
      with %Forge.Grants.Request{} = request <- Grants.decision_for_spec(job) do
        %{
          "decision" => Atom.to_string(request.status),
          "granted" => Grants.Words.held(project.name, grant),
          "by" => request.decided_by && request.decided_by.email,
          "comment" => request.comment
        }
      end

    %{spec | access: Grants.Words.access(project.name, grant), access_decision: decision}
  end

  # **What the ticket was told about work done outside forge** (`docs/design/outside-work.md` § What
  # later jobs are told): every take-over of the ticket that was handed back, oldest first, as the
  # string-keyed maps the manifest draws. Read at assignment, so a job made before a take-over and
  # placed after its hand-back is told, and one still open is not in it — the ticket is held, and
  # nothing is placed. `by` and `back_by` are event actors with the person's email or the token's
  # name as `name`, so the manifest need not look anyone up.
  @doc false
  @spec outside_of(String.t()) :: [map()]
  def outside_of(ticket_id) do
    from(t in Forge.Tickets.Takeover,
      where: t.ticket_id == ^ticket_id and not is_nil(t.handed_back_at),
      order_by: [asc: fragment("seq")],
      preload: [:user, :back_user, :token, :back_token, :via_token, :back_via_token]
    )
    |> Repo.all()
    |> Enum.map(&outside_entry/1)
  end

  defp outside_entry(%Forge.Tickets.Takeover{} = takeover) do
    commits = takeover.commits || %{}

    %{
      "by" => named(Forge.Tickets.Takeover.taker(takeover), takeover.user),
      "at" => DateTime.to_iso8601(takeover.taken_at),
      "via" => takeover.via,
      "state" => takeover.state,
      "back_by" => named(Forge.Tickets.Takeover.returner(takeover), takeover.back_user),
      "back_at" => DateTime.to_iso8601(takeover.handed_back_at),
      "back_via" => takeover.back_via,
      "to" => takeover.to_state,
      "commits" => commits["list"] || [],
      "more" => commits["more"] || 0,
      "note" => takeover.note
    }
  end

  defp named(nil, _user),
    do: %{"kind" => "unknown", "id" => nil, "name" => "someone since removed"}

  defp named(actor, user) do
    actor
    |> Forge.Events.encode_actor()
    |> Map.put_new("name", user && user.email)
  end

  # What a ticket conversation may ask the engine for (`docs/design/conversations.md` § Taking a
  # transition): the same edges a person is offered, each with the `approve` list its choice would
  # record.
  #
  # **`parsed_workflow/1`, never `workflow/1`.** A pinning validated at admission can stop being
  # buildable later as the grammar moves on, and `workflow/1` raises on one that has. This runs for
  # every ticket chat assignment, inside `assign/2` after `mark_started` has set the row running,
  # so a raise here fails the job — on precisely the broken ticket a conversation is the way to
  # rescue. Nothing is offered instead, and the manifest says why.
  defp moving(nil), do: nil

  defp moving(%Ticket{} = ticket) do
    # Parsed once. Both halves of this asked separately before, which was two parses of the same
    # map per chat assignment for one answer.
    parsed = Tickets.parsed_workflow(ticket)

    %{
      "transitions" => chat_transitions(ticket, parsed),
      "jumps" => chat_jumps(ticket, parsed),
      "pending" => ticket.pending_transition,
      "job_live" => live?(ticket.id, ticket.state),
      "workflow_broken" => match?({:error, _}, parsed)
    }
  end

  # The targets a request reaches by a declared edge: `Engine.offered_edges/2` and no second walk of
  # the workflow, routed as the request is (`ForgeCore.Engine.route/4`), so the list says what a
  # request for each does. A target several edges reach with no bare one is not here: it is a
  # jump (`chat_jumps/2`).
  defp chat_transitions(%Ticket{} = ticket, {:ok, workflow}) do
    offered = Engine.offered_edges(ticket, workflow)

    offered
    |> Enum.map(& &1.to)
    |> Enum.uniq()
    |> Enum.flat_map(fn to ->
      case ForgeCore.Engine.route(workflow, ticket.state, to, offered) do
        # What taking it records, which out of an integrating state into a merge includes the
        # changeset whether the edge lists it or not (`ForgeCore.Workflow.approving/2`).
        {:edge, edge} ->
          [%{"to" => to, "approve" => ForgeCore.Workflow.approving(workflow, edge).approve}]

        :jump ->
          []
      end
    end)
    |> Enum.sort_by(& &1["to"])
  end

  defp chat_transitions(%Ticket{}, {:error, _errors}), do: []

  # Every other state of the pinned workflow, each with what a jump there is still missing
  # (`missing_inputs/3`, the whole road the jump starts): the documents a chat may write first.
  defp chat_jumps(%Ticket{} = ticket, {:ok, workflow}) do
    for to <- Engine.jumps(ticket, workflow) do
      %{
        "to" => to,
        "merges" => Workflow.merges_on_enter?(workflow, to),
        "missing" => missing_inputs(ticket, workflow, to)
      }
    end
  end

  defp chat_jumps(%Ticket{}, {:error, _errors}), do: []

  @doc """
  The documents a person's move to `state_name` would leave a job on its road unable to start: the
  inputs `ForgeCore.Workflow.road_needs/2` says the run it begins reads before a person next
  decides, that have no version — `[{document, [state that reads it, …]}]`. A command state, a
  chat step, a human state and a final state read nothing themselves, and the walk goes through
  the first of them and stops at the others (`docs/design/workflow-grammar-v1.md` § Jumping).

  **The same `input/4` and `required_input?/3` the creation reads**, so what a page or a manifest
  says is missing is what the move would be refused for.
  """
  @spec missing_needs(Ticket.t(), Workflow.t(), String.t()) :: [{String.t(), [String.t()]}]
  def missing_needs(%Ticket{} = ticket, %Workflow{} = workflow, state_name) do
    case Workflow.road_needs(workflow, state_name) do
      [] ->
        []

      needs ->
        repo_path = ticket |> Tickets.project_of() |> Projects.repo_path()

        for {name, _states} = need <- needs,
            match?({:error, _}, input(Repo, ticket, repo_path, name)),
            do: need
    end
  end

  @doc """
  The names `missing_needs/3` lists, and, into a state that merges, the `changeset` or
  `commit-message` a merge needs and cannot be attempted without: what a picker, a manifest or a chat
  says a move is still missing, which is what it would be refused for
  (`docs/design/workflow-grammar-v1.md` § Jumping).
  """
  @spec missing_inputs(Ticket.t(), Workflow.t(), String.t()) :: [String.t()]
  def missing_inputs(%Ticket{} = ticket, %Workflow{} = workflow, state_name) do
    merging = Workflow.merges_on_enter?(workflow, state_name)

    names = for {name, _states} <- missing_needs(ticket, workflow, state_name), do: name

    names ++ merge_inputs(ticket, merging)
  end

  defp merge_inputs(_ticket, false), do: []

  defp merge_inputs(ticket, true) do
    changeset = if match?({:error, _}, Forge.Merge.changeset(ticket)), do: ["changeset"], else: []

    message =
      if Forge.Merge.commit_message_missing?(ticket),
        do: [Workflow.commit_message_artifact()],
        else: []

    changeset ++ message
  end

  # An integrating job's checkout fetches the default branch too, and so does a conversation's;
  # every other job's does not (`docs/design/git-hosting.md` § The job's own git).
  #
  # **A conversation is told the project's, not a spec's.** It has no `integration` of a state's,
  # and it is the one job kind whose agent fetches and merges the default branch on its own
  # initiative — which it could not do at all without this, and whose merge the squash dropped
  # because nothing named a branch to keep (ticket 11, `docs/design/conversations.md` § Commits).
  # Reading is all it adds: the chat's token writes `refs/heads/chat/<id>` and nothing else
  # (`Forge.Git.Tokens.issue_for_job/3`), and `pre-receive` refuses the default branch from it.
  defp put_default_branch(git, %Job{kind: :workflow} = job, _project) do
    case spec(job).integration do
      %{"default_branch" => branch} -> Map.put(git, "default_branch", branch)
      nil -> git
    end
  end

  # The struct, not a map with the key: `assignment/4` is given a `Project.t()`, and a clause that
  # matched anything with a `default_branch` would let a partial one fall through to the catch-all
  # and hand a conversation no default branch at all — this ticket's own failure, silently. An
  # equivalent mutant, since every caller passes the struct: loosening it is caught by nothing,
  # which is the reason to write the tight one rather than a test for it.
  defp put_default_branch(git, %Job{kind: :chat}, %Project{default_branch: branch}),
    do: Map.put(git, "default_branch", branch)

  defp put_default_branch(git, %Job{}, _project), do: git

  @doc """
  What this job runs on: the most specific thing that says so.

  A state's model, then the project's, then nil — and nil is not "no model", it is the machine's,
  which is the platform-wide setting the worker was built with. A plain conversation has no state,
  so the first link is the model it was opened with.

  Resolved here and carried in the spec, so the worker is told rather than deciding: the platform
  knows the state and the project, and a machine knows neither.
  """
  @spec model_for(Job.t()) :: String.t() | nil
  def model_for(%Job{kind: :chat} = job), do: job.model || project_dial(job, :model)

  def model_for(%Job{} = job), do: spec(job).model || project_dial(job, :model)

  @doc """
  What ran, or will, as a row says it: the harness and its model, `Codex · gpt-5`. The model is the
  job's own, else the `project`'s for the job's harness; a job with none says only the harness. A
  command runs no harness and has no line. Takes the project the page already holds, since a row
  is drawn per job and the chain's own lookup (`model_for/1`) reads the project each time.
  """
  @spec harness_line(Job.t(), Forge.Projects.Project.t()) :: String.t() | nil
  def harness_line(%Job{kind: :command}, _project), do: nil

  def harness_line(%Job{} = job, project) do
    harness = harness(job)
    own = if job.kind == :chat, do: job.model, else: spec(job).model

    fallback =
      case harness do
        "codex" -> project.codex_model
        _claude -> project.model
      end

    [Forge.Harness.label(harness), own || fallback]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" · ")
  end

  # **The project's setting for the job's own harness**, which is where the chains part: Claude
  # Code's are the project's `model` and `effort` and Codex's are its `codex_model` and
  # `codex_effort`, so a project that sets one harness's dials never changes the other's job.
  defp project_dial(%Job{project_id: nil}, _dial), do: nil

  defp project_dial(%Job{project_id: project_id} = job, dial) do
    field =
      case {harness(job), dial} do
        {"codex", :model} -> :codex_model
        {"codex", :effort} -> :codex_effort
        {_claude, dial} -> dial
      end

    Repo.one(from p in Projects.Project, where: p.id == ^project_id, select: field(p, ^field))
  end

  @doc """
  How hard this job thinks: the most specific thing that says so.

  The same chain as `model_for/1`, link for link — a state's effort, then the project's, then nil
  for the machine's, which is the platform-wide setting the worker was built with. A conversation
  has no state (a step's is its state's own), so the first link is the effort it was opened with.

  Resolved here and carried in the spec for the same reason: the platform knows the state and the
  project, and a machine knows neither.
  """
  @spec effort_for(Job.t()) :: String.t() | nil
  def effort_for(%Job{kind: :chat} = job), do: job.effort || project_dial(job, :effort)

  def effort_for(%Job{} = job), do: spec(job).effort || project_dial(job, :effort)

  # A ticket chat gets every document on the ticket, which is more than any one of its jobs is
  # handed and is the point: it is for asking about, or fixing, the work in flight. A project chat
  # gets what it wrote itself. Every start of a conversation begins with `out/` empty, a resumed
  # reopen included, so without this a reopened project chat could not see a document it wrote an
  # hour ago,
  # while a ticket chat's came back as the ticket's (`docs/design/conversations.md` § Context).
  # Its proposals are its own too, and are left out: they are backlog, not documents, and an open
  # one is already in `tickets/index.md`.
  defp chat_inputs(%Job{} = chat, nil) do
    chat
    |> Conversations.document_scope()
    |> Artifacts.latest_documents()
    |> Enum.reject(&Workflow.proposal?(&1.name))
    |> Enum.map(&as_input/1)
  end

  # The ticket's documents, except that `commit-message` is the conversation's own: it says what a
  # merge of *this branch* would commit, so a ticket chat writes it in its own scope
  # (`Forge.Conversations.document_scope/2`) and must be handed back the one it wrote rather than
  # the one the ticket's merging state wrote about the whole changeset. Replaced and not appended:
  # a job's inputs are by name, and two documents called `commit-message` is not a list anything
  # can read.
  defp chat_inputs(%Job{} = chat, %Ticket{id: ticket_id}) do
    name = Workflow.commit_message_artifact()

    own =
      chat
      |> Conversations.document_scope(name)
      |> Artifacts.latest_documents()
      |> Enum.filter(&(&1.name == name))

    ticket_id
    |> Artifacts.latest_documents()
    |> Enum.reject(&(&1.name == name))
    |> Enum.concat(own)
    |> Enum.map(&as_input/1)
  end

  defp as_input(document),
    do: %Input{name: document.name, version: document.version, content: document.content}

  # A job a person extended runs on what they gave it: the extension's tokens are the base the
  # budget is lowered from, its turns the run's turn ceiling (the spec's own where it gave none), and
  # the spec carries the extension for the prompt — `Forge.Jobs.Extensions`, `ForgeCore.Prompt`. The
  # stored spec is not touched; this is the copy the run is handed, as `lower_budget/3`'s is. Every
  # run of the job after its first extension carries its latest one — a resume after a question
  # too — because each of them gets the job's current ceiling, as each gets the declared one
  # otherwise (`docs/design/capacity.md`).
  defp put_extension(%Spec{} = spec, %Job{} = job) do
    case Extensions.current(job) do
      nil ->
        spec

      %Extension{} = extension ->
        budget = %{
          spec.budget
          | tokens: extension.tokens,
            turns: extension.turns || spec.budget.turns
        }

        %{
          spec
          | budget: budget,
            extension: %{
              "number" => Extensions.number(extension),
              "tokens" => extension.tokens,
              "turns" => extension.turns,
              "note" => extension.note,
              "exhausted" =>
                extension.exhausted && extension.exhausted |> Job.to_wire() |> Atom.to_string(),
              # Told of the extension by the run it was given to only: a later run of the job keeps
              # the extension's ceiling and is told what any resume is (`ForgeCore.Prompt`).
              "later_run" => Extensions.later_run?(job, extension),
              "used_tokens" => job.usage,
              "used_turns" => job.turns,
              "runs" => Repo.aggregate(from(r in Run, where: r.job_id == ^job.id), :count)
            }
        }
    end
  end

  # **How the run begins, for the run that opens a carried start only**: the extension's first run
  # (the way its extension chose) or an attempt's first run on the session it carries on from. A
  # later run of either holds a session of its own and resumes as any run does, so is told nothing
  # of it. The worker compacts when it says `compact` (`docs/design/worker-channel.md`
  # § Protocol 22), and the prompt says how the attempt began (`ForgeCore.Prompt`).
  defp put_start(%Spec{extension: %{"later_run" => false}} = spec, %Job{} = job) do
    case Extensions.current(job) do
      %Extension{start: way, start_size: size} when way in [:resume, :compact] ->
        %{spec | start: %{"way" => Atom.to_string(way), "size" => size}}

      _none_or_unrecorded ->
        spec
    end
  end

  defp put_start(%Spec{} = spec, %Job{} = job) do
    if Start.required?(job), do: %{spec | start: Start.spec_start(job)}, else: spec
  end

  # The job row's `spec` is written once and never rewritten — the invariant holds for what was
  # declared. Only the copy the harness runs with is narrowed, and the difference is an event,
  # without which a job stopping at a tenth of its declared budget is inexplicable later.
  defp lower_budget(spec, %Job{} = job, %Ticket{} = ticket) do
    workflow = Tickets.workflow(ticket)
    {tokens, binding} = Spend.effective_tokens(spec.budget.tokens, ticket, workflow)
    spec = put_allowance(spec, ticket, workflow)

    if binding == :state or tokens >= spec.budget.tokens do
      spec
    else
      Events.append("job.budget_lowered", :system, %{
        ticket_id: ticket.id,
        job_id: job.id,
        payload: %{
          "spec_tokens" => spec.budget.tokens,
          "effective_tokens" => tokens,
          "binding" => Atom.to_string(binding)
        }
      })

      budget =
        Map.merge(spec.budget, %{
          tokens: tokens,
          declared: spec.budget.tokens,
          lowered_by: Atom.to_string(binding)
        })

      %{spec | budget: budget}
    end
  end

  # The commit the previous attempt of this state read as its `changeset`, for a job that reads one:
  # read from that job's own stored spec, which pinned it when it was made.
  defp previous_changeset(%Job{kind: :workflow, attempt: n} = job, %Spec{inputs: inputs})
       when is_integer(n) and n > 1 do
    with true <- Enum.any?(inputs, &(&1.name == Workflow.changeset_artifact())),
         %Job{spec: %{"inputs" => previous}} <-
           Repo.one(previous_attempt(job.ticket_id, job.state, n)),
         %{"version" => sha} <-
           Enum.find(previous, &(&1["name"] == Workflow.changeset_artifact())) do
      sha
    else
      _none -> nil
    end
  end

  defp previous_changeset(%Job{}, _spec), do: nil

  # The conflict that sent the ticket here: the later of the merge's (`ticket.merge_conflicted`) and
  # an update step's (`ticket.branch_updated` with result `conflicted`). **Not "the latest
  # `ticket.branch_updated`"**: a visit that came after a conflict and found the branch current says
  # nothing about what is wrong now, and a step's conflict is recorded on that event alone
  # (`docs/design/workflow-grammar-v1.md` § Bringing the branch up to date). `cause` says which, so
  # the manifest says what conflicted.
  defp latest_conflict(%Ticket{id: id}) do
    merge = Events.latest_for_ticket(id, "ticket.merge_conflicted")
    update = Events.latest_for_ticket(id, "ticket.branch_updated")

    case {merge, update} do
      {nil, %{payload: %{"result" => "conflicted"} = payload}} ->
        Map.put(payload, "cause", "update")

      {%{seq: merged}, %{seq: updated, payload: %{"result" => "conflicted"} = payload}}
      when updated > merged ->
        Map.put(payload, "cause", "update")

      {%{payload: payload}, _update} ->
        payload

      {nil, _update} ->
        %{}
    end
  end

  # What an integrating job is told, read when it runs: the default branch's head, what the
  # ticket's latest conflict was, and the merges that landed since its base, first-parent and
  # newest first (`docs/design/job-prompt.md` § Integrating the default branch).
  defp integration_now(nil, _entered, _ticket), do: nil

  defp integration_now(%{"default_branch" => branch} = stored, entered, %Ticket{} = ticket) do
    repo = ticket |> Tickets.project_of() |> Projects.repo_path()

    # **A jump into the state has no conflict behind it**, and the one the ticket's last merge or
    # update left is not what sent it here: reading it would hand the job paths that conflicted
    # weeks ago (`docs/design/job-prompt.md` § Integrating the default branch).
    conflict = if jumped?(entered), do: %{}, else: latest_conflict(ticket)

    {head, landed} =
      with {:ok, head} <- Git.resolve(repo, "refs/heads/" <> branch),
           {:ok, log} <- Git.log(repo, ticket.base_commit, head, first_parent: true) do
        {head, log}
      else
        _unreadable -> {nil, []}
      end

    Map.merge(stored, %{
      "head" => head,
      "base" => ticket.base_commit,
      "cause" => conflict["cause"],
      "paths" => conflict["paths"] || [],
      "changeset" => conflict["changeset"],
      "merges" =>
        landed
        |> Enum.take(@landed_shown)
        |> Enum.map(&%{"sha" => &1.sha, "subject" => &1.subject}),
      "more" => max(length(landed) - @landed_shown, 0)
    })
    |> then(&if(jumped?(entered), do: Map.put(&1, "jump", true), else: &1))
  end

  # What the ticket has left of its allowance, beside the job's own budget: a job weighing whether
  # another round is worth it was left to guess at the one figure that decides it
  # (`docs/design/capacity.md` § Spend caps).
  defp put_allowance(spec, ticket, %Workflow{limits: %{ticket_tokens: cap}} = workflow)
       when is_integer(cap) do
    left = Spend.ticket_remaining(ticket, workflow)
    limit = Spend.ticket_cap(ticket, workflow)
    %{spec | budget: Map.merge(spec.budget, %{ticket_left: left, ticket_limit: limit})}
  end

  defp put_allowance(spec, _ticket, _workflow), do: spec

  # -- waiting --------------------------------------------------------------------------------

  @doc """
  Records why a pending job was not placed, unless that is already what it says.

  One `job.waiting` event per *change* of reason, never one per pass: the scheduler asks every
  two seconds and `events` is append-only, so an event per ask would bury the job's history
  under one sentence (`docs/design/provisioning.md` § The gate). `reason` is what is compared;
  `text` is the sentence the operator reads, kept beside it so the log says what was shown.

  Compared with `current_wait/1`, the same reading the pages draw, so what counts as the
  current reason is decided once.
  """
  @spec record_wait(Job.t(), String.t(), String.t()) :: :ok
  def record_wait(%Job{} = job, reason, text) do
    case current_wait(job) do
      %Event{payload: %{"reason" => ^reason}} ->
        :ok

      _changed_or_first ->
        {:ok, event} =
          Events.append("job.waiting", :system, %{
            ticket_id: job.ticket_id,
            job_id: job.id,
            payload: %{"reason" => reason, "text" => text}
          })

        # Per job for a conversation's page, and per ticket for the ticket's timeline and the
        # job's own page, which is what each of them is subscribed to. Not `notify_changed/1`:
        # the reason a job waits is on no row of a list of conversations, so waking them for it
        # would redraw what has not changed.
        Events.notify_job(job.id, event)
        if job.ticket_id, do: Events.notify(job.ticket_id)
        :ok
    end
  end

  @doc """
  Why a pending job is waiting: its latest `job.waiting` since it last started, or nil.

  **Since it last started**, because `job.started` is the first thing an assignment writes: a
  job that ran and came back to the queue — requeued, recovered, a conversation reopened — is
  waiting afresh, and what held it up before is history.

  **Nil for a job that is not pending**, whatever its log holds. A job can leave the queue
  without starting — the scheduler fails one that raised on its way to a worker — and its last
  wait is then not why it is anything.

  Not the job status `:waiting`, which is a job stopped on a question.
  """
  @spec current_wait(Job.t()) :: Event.t() | nil
  def current_wait(%Job{status: :pending, id: id}), do: Map.get(current_waits([id]), id)

  def current_wait(%Job{}), do: nil

  @doc """
  `current_wait/1` for many jobs at once, as `%{job_id => Event}`: only the jobs whose latest
  such event is a wait are in it, so a missing key means "not waiting, or never has".

  One query for any number of jobs. Its one caller now is `current_wait/1`, with a single id; the
  queue's old under-way group asked about every pending job it could see. It does **not** filter by
  status, because it is given ids and not rows; `current_wait/1` is the clause that holds the
  `:pending` half of the contract.
  """
  @spec current_waits([String.t()]) :: %{String.t() => Event.t()}
  # An equivalent mutant, kept for the round trip it saves: `job_id in ^[]` selects nothing and
  # `Map.new([])` is `%{}`, so removing this clause changes nothing a test can see — a page with
  # no pending job would simply ask the database for the empty set.
  def current_waits([]), do: %{}

  def current_waits(job_ids) do
    Repo.all(
      from e in Event,
        where: e.job_id in ^job_ids and e.type in ["job.waiting", "job.started"],
        distinct: e.job_id,
        # `asc: e.job_id` is an equivalent mutant: Ecto prepends a `distinct` expression to
        # `order_by` itself (`deps/ecto/lib/ecto/query.ex`), so removing it changes neither the
        # SQL's meaning nor the rows. It is written out so that Postgres' rule for `DISTINCT ON`
        # — the leading sort key must be the distinct expression — is visible beside the
        # `desc: e.seq` that depends on it.
        order_by: [asc: e.job_id, desc: e.seq]
    )
    |> Enum.filter(&(&1.type == "job.waiting"))
    |> Map.new(&{&1.job_id, &1})
  end

  @doc """
  Records that the worker wrote a chat's message to its harness (`job.harness.delivered`, protocol
  15), **once**: the worker acks and resends it until the platform answers
  (`docs/design/worker-channel.md` § Protocol 15), so a message it says twice — the ack lost on a
  reconnect — is recorded the first time only. A second one would be newer than whatever followed
  the first, and the chat's list reads *waiting* from its newest delivery
  (`Forge.Conversations.summaries/1`): a chat waiting for its person would read as the agent working.
  """
  @spec record_delivery(String.t(), String.t()) :: :ok
  def record_delivery(job_id, message_id) when is_binary(message_id) do
    already? =
      Repo.exists?(
        from e in Event,
          where: e.job_id == ^job_id and e.type == "job.harness.delivered",
          where: fragment("? ->> 'message_id' = ?", e.payload, ^message_id)
      )

    if already?,
      do: :ok,
      else:
        record_harness_event(job_id, %{
          type: "job.harness.delivered",
          payload: %{"message_id" => message_id}
        })
  end

  @doc """
  Records one harness event against its job. Events arrive over the channel and are the
  timeline, not the contract: one that cannot be written is logged and dropped rather than
  failing anything.
  """
  @spec record_harness_event(String.t(), ForgeCore.Job.Event.t()) :: :ok
  def record_harness_event(job_id, %{type: "job.harness." <> _rest = type, payload: payload}) do
    job =
      Repo.one(
        from j in Job,
          where: j.id == ^job_id,
          select: %{
            id: j.id,
            kind: j.kind,
            project_id: j.project_id,
            ticket_id: j.ticket_id,
            credential_id: j.credential_id
          }
      ) || %{id: job_id, kind: nil, project_id: nil, ticket_id: nil, credential_id: nil}

    payload = json_safe(payload)

    # **A running counter, not recorded** (`docs/design/storage.md` § Retention and archiving): refused here, so
    # a worker of any release that still sends one cannot write them back into the log.
    if thinking_tokens?(type, payload),
      do: Logger.debug("refused a thinking_tokens notice for job #{job_id}"),
      else: append_harness(job, type, payload)

    :ok
  end

  # **Only the harness's own namespace.** The rest of the log is the platform's record of what
  # happened, and is read back as such: a `job.finished` names the log a parent's next spec is
  # handed a token for, a `job.parked` the batch it resumes on, a `commands.decided` whether a
  # command state has been decided. A worker holding a job could write any of them for it.
  def record_harness_event(job_id, %{type: type}) do
    Logger.warning("dropped an event of type #{inspect(type)} for job #{job_id}: not a harness's")
  end

  defp append_harness(job, type, payload) do
    case Events.append(type, {:job, job.id}, %{
           ticket_id: job.ticket_id,
           job_id: job.id,
           payload: stamp(payload, type, job.credential_id)
         }) do
      {:ok, event} ->
        Events.notify_job(job.id, event)
        # The lists of conversations hear each block of a reply; the queue does not: words said
        # mid-turn change nothing it draws, and the turn's end — `chat.turn`, recorded by
        # `Conversations.record_turn/2` — is what starts a conversation waiting and says so.
        if said?(event), do: Events.notify_chat(job, queue: false)
        # A window report is what `/usage` draws a credential's figures from: it hears the one
        # credential the report was stamped with, and no other event of the stream.
        if type == "job.harness.rate_limit", do: Events.notify_credentials([job.credential_id])

      {:error, changeset} ->
        Logger.warning("dropped harness event #{type}: #{inspect(changeset.errors)}")
    end
  end

  # Whether an event is the agent speaking, by the rule `Conversations.summaries/1` reads: a
  # `job.harness.text` that is not a subagent's report. Only that changes a row of a list of
  # conversations — tool calls and usage arrive many times a turn and change none of it.
  defp said?(%Event{type: "job.harness.text", payload: payload}),
    do: is_nil(payload["parent_tool_use_id"])

  defp said?(%Event{}), do: false

  defp json_safe(term), do: term |> Jason.encode!() |> Jason.decode!()

  defp thinking_tokens?("job.harness.notice", %{"subtype" => "thinking_tokens"}), do: true
  defp thinking_tokens?(_type, _payload), do: false

  # **A limit is an account's**, so a `rate_limit` event is stamped with the credential the job ran
  # on when it arrived — which is what `Forge.Credentials.limited/2` reads to know whose window it
  # describes. Stamped here and not looked up later through the job: a job whose credential was
  # replaced would otherwise move its old credential's window onto the new one
  # (`docs/design/credentials.md` § Rate limits are per credential).
  #
  # **Always overwritten, nil included.** The payload arrives from the worker, and one carrying a
  # `credential_id` of its own would otherwise mark somebody else's credential limited and steer
  # every pick away from it.
  defp stamp(payload, "job.harness.rate_limit", credential_id),
    do: Map.put(payload, "credential_id", credential_id)

  defp stamp(payload, _type, _credential_id), do: payload

  defp mark_started(%Job{} = job, %Worker{} = worker, credential) do
    now = DateTime.utc_now(:second)

    Multi.new()
    |> Multi.run(:row, fn repo, _changes -> still_pending(repo, job) end)
    |> Multi.run(:warm_epoch, fn repo, _changes -> {:ok, warm_epoch(repo, job)} end)
    |> Multi.update(:job, fn %{warm_epoch: warm_epoch} ->
      Job.progress_changeset(job, %{
        status: :running,
        worker_id: worker.id,
        credential_id: credential && credential.id,
        started_at: job.started_at || now,
        warm_epoch: warm_epoch
      })
    end)
    |> Runs.open(job, worker, credential, now, Extensions.to_tell(job))
    |> put_credential_changed(job, credential)
    |> Events.log(:event, "job.started", :system, %{
      ticket_id: job.ticket_id,
      job_id: job.id,
      payload: %{"resume" => resume_source(job) != nil}
    })
    |> Repo.transaction()
    |> case do
      {:ok, %{job: job}} ->
        Events.notify_changed(job)
        {:ok, job}

      {:error, :row, changed, _changes} ->
        {:error, changed}

      # The index on live exclusive runs said no: another run took the login between the pick and
      # this insert. It is the same answer as a pick that found it held, and the job waits.
      {:error, :run, %Ecto.Changeset{}, _changes} ->
        {:error, {:held, held_harness(credential)}}

      # `Repo.transaction/1` reports a Multi failure as a four-tuple, which callers are not
      # promised and `Forge.Jobs.Scheduler` does not match.
      {:error, failed, reason, _changes} ->
        {:error, {failed, reason}}
    end
  end

  # The ticket's warm epoch as a command starts, written on its row and told to its worker, so that
  # a clear that lands later makes the copy this command keeps unusable
  # (`docs/design/worker-tier.md` § The command copy). Nil for every other kind of job.
  defp warm_epoch(repo, %Job{kind: :command, ticket_id: ticket_id}),
    do: repo.one!(from t in Ticket, where: t.id == ^ticket_id, select: t.warm_epoch)

  defp warm_epoch(_repo, %Job{}), do: nil

  defp held_harness(%{harness: harness}), do: String.to_existing_atom(harness)

  # **The row is still pending, whatever the struct says.** A pass holds the rows `pending/2` gave
  # it for as long as the pass takes, and a conversation can be closed in the meantime; writing
  # `running` from the old struct started a chat that had ended, on a branch already deleted.
  # Asked of the row, not compared with the struct, because pending is the only status a job is
  # started from. Locked, so a close waiting on the same row sees `running` and asks the worker
  # instead (`Forge.Conversations.close/2`).
  #
  # **And its ticket is not on hold**, read `FOR SHARE` in the same transaction: `pending/2` left a
  # held ticket's job out, but a pass reads it once and places it later, and a hold committed in
  # between would otherwise be placed anyway. A hold takes the row `FOR UPDATE`, so one of the two
  # waits for the other. A conversation is not gated (`pending/2`).
  defp still_pending(repo, %Job{id: id, kind: kind, ticket_id: ticket_id}) do
    case repo.one!(from j in Job, where: j.id == ^id, lock: "FOR UPDATE", select: j.status) do
      :pending -> not_held(repo, kind, ticket_id)
      now -> {:error, {:changed, now}}
    end
  end

  defp not_held(_repo, :chat, _ticket_id), do: {:ok, :pending}

  defp not_held(repo, _kind, ticket_id) do
    held =
      repo.one!(from t in Ticket, where: t.id == ^ticket_id, lock: "FOR SHARE", select: t.held_at)

    # Read under the lock `Dependencies.add/3` takes on the ticket, so a claim and an add cannot
    # cross.
    cond do
      held != nil -> {:error, {:changed, :held}}
      Forge.Tickets.Dependencies.unstartable?(repo, ticket_id) -> {:error, {:changed, :waiting}}
      true -> {:ok, :pending}
    end
  end

  # A job keeps its credential while it is usable, so a different one here means the first was
  # revoked or taken out of the project mid-job — and the job's whole cost now lands on the new
  # one. That is the one inexactness in a credential's spend, and this event is how anyone reading
  # the figure later finds it (`docs/design/credentials.md` § How a job picks).
  defp put_credential_changed(multi, %Job{credential_id: nil}, _credential), do: multi
  defp put_credential_changed(multi, %Job{credential_id: id}, %{id: id}), do: multi

  defp put_credential_changed(multi, %Job{} = job, credential) do
    Events.log(multi, :credential_changed, "job.credential_changed", :system, %{
      ticket_id: job.ticket_id,
      job_id: job.id,
      payload: %{"from" => job.credential_id, "to" => credential.id}
    })
  end

  @doc """
  Records a runner result, then lets the engine decide what follows. Recording (documents,
  transcript, changeset head, status, accounting, event) is one transaction that never
  depends on the follow-up; if creating the next job fails, the ticket is stuck with the
  reason rather than the result being lost. A resume that never reached the harness is
  re-queued as a fresh run.

  The push is the worker's now, and it happens before the worker reports at all
  (`docs/design/worker-tier.md` § Git): the branch already carries what the agent wrote by the
  time this is called, so there is nothing left for the platform to push.
  """
  @spec complete(String.t(), Result.t()) :: {:ok, Job.t()} | {:error, :already_recorded | term()}
  def complete(job_id, %Result{} = result),
    do: job_id |> do_complete(result) |> pruned(job_id)

  defp do_complete(job_id, %Result{} = result) do
    result = result |> moved_without_outcome() |> start_failed()
    job = get!(job_id)
    ticket = job.ticket_id && Tickets.get!(job.ticket_id)
    # What a swap of this run's credential already counted is not counted again
    # (`Forge.Jobs.Swap.netted/2`).
    {harness, swapped?} = Swap.netted(job.id, result.harness)
    result = %{result | harness: harness}

    cond do
      # A conversation never sends one: it ends by hibernating, because it has no outcome to
      # report. One arriving anyway is a worker the platform does not understand, and recording
      # it would run the whole workflow follow-up over a job with no outcome for it to act on.
      job.kind == :chat ->
        {:error, :not_a_workflow_job}

      # The worker re-sends a result until it is acked, so the platform has to be able to
      # hear the same one twice. Keyed by the job: a job is recorded once. Not "is it running":
      # a worker that rejoins before its result is acked has the job re-queued under it
      # (`WorkerChannel.reconcile/2`), and the result that follows is still the run's answer.
      recorded?(job) ->
        settle_recorded(job, result)

      # A command's result is its exit status and its log (`docs/design/commands.md`).
      job.kind == :command ->
        Commands.complete(job, ticket, result)

      true ->
        complete_run(job, ticket, result, swapped?)
    end
  end

  # What a run's result comes to once it is known to be a workflow job's first hearing of it.
  defp complete_run(job, ticket, result, swapped?) do
    cond do
      # A request for access beats whatever else the run reported — its outputs are not read, and
      # the commands it asked to run are dropped — because the run ended to wait for a person.
      # **Not a run whose branch moved under it**: that run's kept work is named by the stop
      # below, and a park that recorded nothing of it would leave the ticket unaware and the
      # resumed run on a branch that does not hold its edits.
      access_open?(job) and result.branch_moved == nil ->
        complete_for_access(job, ticket, result)

      # An agent that asked for commands: the run is over and the job is not.
      result.status == :parked ->
        park(job, ticket, result)

      # Before a failed resume: a resume refused by the limit never got going either, and must
      # keep the session it will resume once there is a credential to resume it on.
      stopped_by_limit(result) ->
        requeue_limited(job, ticket, result, swapped?)

      # **A carried start the harness would not reopen is a failure and not a cold run**: an attempt
      # that began by carrying a session on, and an extension's run on the job's own, end in
      # `error` and say so (`docs/design/workflow-grammar-v1.md` § How a return starts). A resume
      # inside a job, which has a session of its own, is still run fresh.
      resume_failed?(job, result) and carried_run?(job) ->
        record_and_follow_up(job, ticket, refused_start(result))

      resume_failed?(job, result) ->
        requeue_fresh(job, ticket, result)

      true ->
        record_and_follow_up(job, ticket, result)
    end
  end

  defp carried_run?(%Job{} = job), do: Start.required?(job) or extension_first_run?(job)

  # **What the worker said of why it failed stays** (`Map.put_new`): a worker that refused the start
  # itself (a session whose file failed its check, a compaction that did not happen) sends only
  # `start_failed`, with no model, which reads like a harness that exited before it started. The
  # words below are for a harness that did, which the worker could not have told.
  defp refused_start(%Result{} = result) do
    failed = %{
      "step" => "session",
      "reason" => "the harness would not reopen the session (it exited before it started)"
    }

    %{result | harness: Map.put_new(result.harness, "start_failed", failed)}
  end

  defp access_open?(%Job{kind: :workflow, status: status} = job)
       when status in [:running, :waiting],
       do: Grants.open_request(job) != nil

  defp access_open?(%Job{}), do: false

  # Heard again while parked for the request: already recorded. Heard from the run that asked:
  # parked.
  defp complete_for_access(%Job{status: :waiting}, _ticket, _result),
    do: {:error, :already_recorded}

  defp complete_for_access(%Job{} = job, ticket, result), do: park_for_access(job, ticket, result)

  # **A run that ended with no outcome of its own and met a moved branch finishes `:cancelled`.**
  # A park or a question has no outcome yet, and the job's row refuses `finished` without one
  # (`Job.progress_changeset/2`), which dropped the report and left the job `running`
  # (ticket 88). `:cancelled` is also what a pause that kept its work finishes as (`kept_result/2`
  # sends it with no outcome, so it comes through here): the run
  # was stopped from outside, and neither `:error` nor `:did_not_converge` claims a failure that did
  # not happen. The stop reads `branch_moved["outcome"]`, never the row's, so *Keep the job's work*
  # still sees the nil it needs.
  defp moved_without_outcome(
         %Result{status: :finished, outcome: nil, branch_moved: %{}} = result
       ),
       do: %{result | outcome: :cancelled}

  defp moved_without_outcome(%Result{} = result), do: result

  # **A start that failed is an `error`, whatever else the worker said**: the session could not be
  # reopened, or the compaction did not happen, and nothing of the attempt's own work was done
  # (`docs/design/workflow-grammar-v1.md` § How a return starts).
  defp start_failed(%Result{status: :finished, harness: harness} = result) do
    if Start.failed(harness), do: %{result | outcome: :error}, else: result
  end

  defp start_failed(%Result{} = result), do: result

  # A job whose result is already in: it finished, **or it was extended since its latest start** —
  # the result of the run before a person's extension, sent again until acked and arriving after
  # the job was reopened. It was recorded when the job finished, and recording it now would finish
  # the reopened job on the old run's outcome: acked, and it changes nothing (`settled/2`).
  defp recorded?(%Job{status: :finished}), do: true
  defp recorded?(%Job{} = job), do: extended_since_started?(job)

  # Whether the job's latest `job.extended` is newer than its latest `job.started`: reopened, and
  # not yet started again, so a result arriving now cannot be the reopened run's.
  defp extended_since_started?(%Job{kind: :workflow, id: id}) do
    Repo.all(
      from e in Event,
        where: e.job_id == ^id and e.type in ["job.extended", "job.started"],
        order_by: [desc: e.seq],
        limit: 1,
        select: e.type
    ) == ["job.extended"]
  end

  defp extended_since_started?(%Job{}), do: false

  # **Stopped by its account's limit, not failed** (`docs/design/credentials.md` § A limit reached
  # mid-run): it ended in error, nobody killed it, and the last window report it saw blocks —
  # read by `Forge.Credentials`' rule for every other report. The report is the result's own and
  # not the timeline's, which is unacked.
  # **Never one whose branch moved under it**: that run pushed nothing and kept its work at
  # `refs/forge/kept/<job>`, and a requeue would resume the session and push over what arrived — the
  # stop is how a person learns where the work is (`docs/design/outside-work.md` § A job's push).
  defp stopped_by_limit(%Result{branch_moved: %{}}), do: nil

  # **Never one whose start failed** (a compaction the limit stopped): the session it would be
  # requeued on is the uncompacted one, and a requeue would resume it as a plain resume — the carried
  # start done without what it asked for. It ends in `error`, naming the step, as a failed start does.
  defp stopped_by_limit(%Result{harness: %{"start_failed" => %{}}}), do: nil

  defp stopped_by_limit(%Result{status: :finished, killed: nil, outcome: :error} = result),
    do: Credentials.blocks_until(result.harness["rate_limit"], DateTime.utc_now())

  defp stopped_by_limit(%Result{}), do: nil

  # The run is recorded as any run is — its cost, its turns, its session, its transcript; its work
  # is already on the branch — and the job goes back to pending with its session rather than on
  # to its outcome. Its documents are not recorded: the job is not done, and its next run writes
  # them. Its machine is let go, because a wait may be a week; the pick decides on the next pass
  # whether it moves to a free credential or waits for the reset.
  #
  # **`swapped?`: a swap already did the recording** (`Forge.Jobs.Swap`): the worker asked for another
  # credential, the platform moved the job and sealed one for it, and the answer never reached the
  # run. The part's usage, turns and login are counted, `job.rate_limited` is written and the run on
  # the credential that was never used is the one closed here, with nothing on it — so none of them is
  # done again.
  defp requeue_limited(job, ticket, result, swapped?) do
    report = result.harness["rate_limit"]
    figure = Runs.figure(result.harness)
    run_id = Runs.latest_id(job.id)

    Multi.new()
    |> put_transcript(ticket, job, result)
    |> Multi.update(
      :job,
      Job.progress_changeset(job, Map.put(accounting(job, result), :status, :pending))
    )
    |> then(fn multi ->
      if swapped?,
        do: multi,
        else: Credentials.put_renew(multi, job, result.harness["credential_return"])
    end)
    # A run a limit stopped may never have read what it was told of a decision: told again.
    |> Grants.untell(job.id)
    |> Runs.close(job.id, DateTime.utc_now(:second), figure,
      resumed: Runs.resumed(result.harness)
    )
    |> Tickets.put_progress(:ticket_cost, ticket, %{usage: ticket.usage + figure.usage})
    |> then(fn multi ->
      if swapped?, do: multi, else: log_rate_limited(multi, job, ticket, result, report, run_id)
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{job: job}} ->
        Tokens.revoke_for_job(job.id)
        Workers.release(job.worker_id)
        Events.notify_changed(job)
        {:ok, job}

      {:error, step, reason, _} ->
        {:error, {step, reason}}
    end
  end

  # The run it ended is named (`run_id`), which is how the job page says *stopped by its usage limit*
  # of it (`docs/design/ui.md` § The job page).
  defp log_rate_limited(multi, job, ticket, result, report, run_id) do
    Events.log(multi, :event, "job.rate_limited", {:job, job.id}, %{
      ticket_id: ticket.id,
      job_id: job.id,
      payload: %{
        "credential_id" => job.credential_id,
        "rate_limit_type" => report["rate_limit_type"],
        "status" => report["status"],
        "resets_at" => report["resets_at"],
        "run_id" => run_id,
        "result" => result_payload(result)
      }
    })
  end

  # A job's run that never got going ends in `error`, having written nothing; one that did not end
  # in `error` is recorded as whatever it was.
  defp resume_failed?(%Job{} = job, %Result{} = result),
    do: resume_refused?(job, result) and result.outcome == :error

  @doc """
  Whether a run asked to resume a session never got going: the harness exited on its own and
  never said which model it runs, which is how it refuses a session it cannot find
  (`docs/measurements.md` § Session resume). A fork is a resume too: the previous attempt's
  session, which the machine may not find.

  A job's is re-queued fresh (`docs/design/claude-code-events.md` § Resume). A conversation's
  session is forgotten, so that the next send starts it cold rather than being refused again
  (`Forge.Conversations.ended/4`).
  """
  @spec resume_refused?(Job.t(), Result.t()) :: boolean()
  def resume_refused?(%Job{} = job, %Result{} = result) do
    resume_source(job) != nil and result.status == :finished and result.killed == nil and
      result.harness["model"] == nil
  end

  defp requeue_fresh(job, ticket, result) do
    Multi.new()
    |> put_transcript(ticket, job, result)
    |> Multi.update(
      :job,
      Job.progress_changeset(job, %{
        status: :pending,
        harness_session_id: nil,
        resume_from_id: nil
      })
    )
    # Codex may refresh its login on start-up, before it fails to find the session: "never got
    # going" is not a safe reading of a run that held one (`Forge.Credentials.put_renew/3`).
    |> Credentials.put_renew(job, result.harness["credential_return"])
    # The platform knows the harness refused the session, whatever the worker said of it.
    |> Runs.close(job.id, DateTime.utc_now(:second), nil, resumed: false, release_extension: true)
    |> Events.log(:event, "job.resume_failed", {:job, job.id}, %{
      ticket_id: ticket.id,
      job_id: job.id,
      payload: result_payload(result)
    })
    |> Repo.transaction()
    |> case do
      {:ok, %{job: job}} ->
        # The fresh run mints its own (`assign/2`); see `requeue/2` for why this one goes now.
        Tokens.revoke_for_job(job.id)
        Events.notify_changed(job)
        {:ok, job}

      {:error, step, reason, _} ->
        {:error, {step, reason}}
    end
  end

  # `docs/design/commands.md` § How an agent invokes. The run is recorded as any run is — its cost,
  # its turns, its session, its transcript — and nothing it wrote is collected: it is not done.
  # What it asked for is decided against its grant, the allowed invocations become command jobs
  # at the commit it pushed, and the job parks on them. With nothing to run it goes straight back
  # to pending, with only the refusals to read, because a job parked on nothing is never woken.
  defp park(job, ticket, %Result{} = result) do
    workflow = Tickets.workflow(ticket)
    decided = Commands.decide(job, spec(job), workflow, result)
    runs? = Enum.any?(decided, &match?({:run, _invocation}, &1))
    batch = Ecto.UUID.generate()
    figure = Runs.figure(result.harness)

    with {:ok, at} <- parked_at(ticket, result) do
      # Once per run, under the row's lock: a parked result re-sent after its ack was lost would
      # otherwise park the job again — a second batch of commands, its cost counted twice. Not
      # by status, which a park with nothing to run has already put back to `pending`.
      Multi.new()
      |> Multi.run(:running, fn repo, _changes -> unparked_run(repo, job.id) end)
      |> put_transcript(ticket, job, result)
      |> Multi.update(
        :job,
        Job.progress_changeset(
          job,
          Map.put(accounting(job, result), :status, if(runs?, do: :parked, else: :pending))
        )
      )
      |> Credentials.put_renew(job, result.harness["credential_return"])
      |> Runs.close(job.id, DateTime.utc_now(:second), figure,
        resumed: Runs.resumed(result.harness)
      )
      |> Tickets.put_progress(:ticket_cost, ticket, %{usage: ticket.usage + figure.usage})
      |> Commands.put_invoked(ticket, workflow, job, decided, at, batch)
      |> Events.log(:event, "job.parked", {:job, job.id}, fn changes ->
        %{
          ticket_id: ticket.id,
          job_id: job.id,
          payload: %{
            "batch" => batch,
            "commit" => at,
            "invocations" => Commands.invocation_entries(decided, at, changes),
            "result" => result_payload(result)
          }
        }
      end)
      |> put_immediate_resume(runs?, job, batch)
      |> Repo.transaction()
      |> case do
        {:ok, %{job: job}} ->
          Tokens.revoke_for_job(job.id)
          Workers.release(job.worker_id)
          Events.notify_changed(job)
          {:ok, job}

        {:error, :running, :already_recorded, _changes} ->
          {:error, :already_recorded}

        {:error, step, reason, _changes} ->
          {:error, {step, reason}}
      end
    end
  end

  # The run is recorded as any run is — its cost, its turns, its session, its transcript — and nothing
  # it wrote is collected: it is not done. The job waits for a person to decide its request, with no
  # machine, and the decision resumes it (`Forge.Operator.grant_access/4`).
  defp park_for_access(job, ticket, %Result{} = result) do
    figure = Runs.figure(result.harness)

    Multi.new()
    |> Multi.run(:running, fn repo, _changes ->
      case repo.one!(from j in Job, where: j.id == ^job.id, lock: "FOR UPDATE", select: j.status) do
        # **The request is read under the lock a decision takes**: one decided since the run's
        # report was read has already found the job running, and resumed nothing. Parked now it
        # would wait for a request nobody can decide; it goes back to the queue, and the resume
        # tells it how the request was decided.
        :running -> {:ok, if(Grants.open_request(job), do: :asked, else: :decided)}
        _recorded -> {:error, :already_recorded}
      end
    end)
    |> put_transcript(ticket, job, result)
    |> Multi.update(:job, fn %{running: asked} ->
      status = if asked == :asked, do: :waiting, else: :pending
      Job.progress_changeset(job, Map.put(accounting(job, result), :status, status))
    end)
    |> Credentials.put_renew(job, result.harness["credential_return"])
    |> Runs.close(job.id, DateTime.utc_now(:second), figure,
      resumed: Runs.resumed(result.harness)
    )
    |> Tickets.put_progress(:ticket_cost, ticket, %{usage: ticket.usage + figure.usage})
    |> Multi.merge(fn
      %{running: :asked} ->
        Events.log(Multi.new(), :event, "job.waiting_for_access", {:job, job.id}, %{
          ticket_id: ticket.id,
          job_id: job.id,
          payload: %{"result" => result_payload(result)}
        })

      %{running: :decided} ->
        Events.log(Multi.new(), :event, "job.interrupted", :system, %{
          ticket_id: ticket.id,
          job_id: job.id,
          payload: %{"reason" => "access_decided"}
        })
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{job: job}} ->
        Tokens.revoke_for_job(job.id)
        Workers.release(job.worker_id)
        Events.notify_changed(job)
        {:ok, job}

      {:error, :running, :already_recorded, _changes} ->
        {:error, :already_recorded}

      {:error, step, reason, _changes} ->
        {:error, {step, reason}}
    end
  end

  # A run starts with `job.started` (`mark_started/3`) and parks at most once, so a `job.parked`
  # later than the latest start is this run's, already recorded.
  defp unparked_run(repo, job_id) do
    job = repo.one!(from j in Job, where: j.id == ^job_id, lock: "FOR UPDATE")

    latest =
      repo.all(
        from e in Event,
          where: e.job_id == ^job_id and e.type in ["job.started", "job.parked"],
          order_by: [desc: e.seq],
          limit: 1,
          select: e.type
      )

    case latest do
      ["job.parked"] -> {:error, :already_recorded}
      _started_or_never -> {:ok, job}
    end
  end

  # The commit the worker pushed before it parked, which is the one its commands run at. A worker
  # that did not say is answered from the branch, which it pushed to before it reported.
  defp parked_at(_ticket, %Result{commit: commit}) when is_binary(commit), do: {:ok, commit}

  defp parked_at(ticket, %Result{}) do
    ticket
    |> Tickets.project_of()
    |> Projects.repo_path()
    |> Git.resolve("refs/heads/" <> ticket.branch)
  end

  # A park with nothing to run is back in the queue in the same update that parks it, and says
  # which batch it resumes on (`Commands.results/1`).
  defp put_immediate_resume(multi, true = _runs?, _job, _batch), do: multi

  defp put_immediate_resume(multi, false, job, batch),
    do: Commands.put_resumed_event(multi, job, batch)

  # A result for a job already finished. `settled/2` settles what the run spent; for a command a
  # person's cancel ended, the result is also the only word of how its run went, so its steps are
  # kept (once: a result is re-sent until it is acked) and its live lines, which nothing else will
  # ever drop, go in five minutes like a finished command's (`Forge.Jobs.Lines`).
  defp settle_recorded(job, result) do
    outcome = settled(job, result.harness)
    if job.kind == :command and job.outcome == :cancelled, do: settle_command(job, result)
    outcome
  end

  defp settle_command(job, result) do
    Forge.Jobs.Lines.drop_later(job.id)

    if Forge.Jobs.Steps.read(job.id) == {:unrecorded, :before} do
      Multi.new() |> Forge.Jobs.Steps.put(job, result.steps) |> Repo.transaction()
    end

    :ok
  end

  defp record_and_follow_up(job, ticket, result) do
    result = Blobs.require_pages(spec(job), result)

    case record(job, ticket, result) do
      {:ok, %{job: job, ticket_cost: ticket} = changes} ->
        Blobs.announce(changes)
        followed_up(job, moved_base(ticket, changes[:base]), result)

      # Finished between the read in `complete/2` and the lock below: its ticket was cancelled.
      {:error, {:still_live, :finished}} ->
        settled(get!(job.id), result.harness)

      {:error, _reason} = error ->
        error
    end
  end

  # The ticket the follow-up reads is the one the cost was added to, read before the result was
  # recorded: a base the result moved has to reach it, or the job made next is handed a changeset
  # diffed against the base from before the integration (`put_base/4`).
  defp moved_base(ticket, nil), do: ticket
  defp moved_base(ticket, %Ticket{base_commit: base}), do: %{ticket | base_commit: base}

  defp followed_up(job, ticket, result) do
    case job.status do
      :finished ->
        # The worktree is the worker's to throw away, and it already has. What is left here
        # is the credential, which is no good to anyone once the job is over, and the
        # worker's memory, which the next job wants back.
        Tokens.revoke_for_job(job.id)
        Workers.release(job.worker_id)
        follow_up(ticket, job, result)

      :waiting ->
        # Stopped on a question: the run is over, and the answer resumes it with a new one.
        # The question is pushed by `Forge.Push.Watch`, which hears the notice below and
        # pushes whatever on the ticket has started waiting — this is one of those.
        Tokens.revoke_for_job(job.id)
    end

    Events.notify_changed(job)
    {:ok, job}
  end

  defp record(job, ticket, result) do
    Multi.new()
    # Locked and re-read: `Engine.cancel/2` locks the same row, so a result and a cancel cannot
    # both win. Without it a result read as running before the cancel committed was recorded after
    # it, and moved the cancelled ticket on to its next state. No test reaches the refusal — it
    # needs the cancel to commit between two statements of this process — so `settled/2`'s own
    # tests are what cover what happens next.
    |> Multi.run(:still_live, fn repo, _changes ->
      case repo.one!(from(j in Job, where: j.id == ^job.id, lock: "FOR UPDATE", select: j.status)) do
        :finished -> {:error, :finished}
        status -> {:ok, status}
      end
    end)
    |> put_documents(ticket, job, result)
    |> Forge.ReleaseTickets.put_rename(ticket, job, result.documents)
    |> put_blobs(ticket, job, result)
    |> put_proposals(job, result)
    |> put_transcript(ticket, job, result)
    |> put_changeset(ticket, job, result)
    |> Multi.update(:job, Job.progress_changeset(job, progress_attrs(job, result)))
    |> Credentials.put_renew(job, result.harness["credential_return"])
    |> Runs.close(job.id, DateTime.utc_now(:second), Runs.figure(result.harness),
      resumed: Runs.resumed(result.harness)
    )
    |> Tickets.put_progress(:ticket_cost, ticket, %{
      usage: ticket.usage + Runs.figure(result.harness).usage
    })
    |> Events.log(:event, "job.#{result.status}", {:job, job.id}, %{
      ticket_id: ticket.id,
      job_id: job.id,
      payload: result_payload(result)
    })
    |> Repo.transaction()
    |> case do
      {:ok, changes} ->
        # What this run's proposals began waiting is pushed now it is committed, never inside.
        Proposals.announce(changes)
        {:ok, changes}

      {:error, step, reason, _} ->
        {:error, {step, reason}}
    end
  end

  # A report for a job already finished. For a job its ticket's cancel ended (`Engine.cancel/2`) it
  # is the machine saying it stopped: what that last run spent is recorded — the cancel closed the
  # run with nothing, and spend is read from runs — and the machine is released, which nothing else
  # does for it. Idempotent, because a report is re-sent until it is acked: the run's cost is set,
  # not added, and the job and ticket move by the difference. Any other finished job's report is a
  # re-send, and changes nothing.
  defp settled(%Job{status: :finished, outcome: :cancelled} = job, harness) do
    figure = Runs.figure(harness)
    delta = figure.usage - latest_run_usage(job.id)
    ticket = job.ticket_id && Tickets.get!(job.ticket_id)

    Multi.new()
    |> Runs.record(job.id, figure)
    |> Multi.update(
      :job,
      Job.progress_changeset(job, %{usage: job.usage + delta})
    )
    |> then(fn multi ->
      if ticket,
        do: Tickets.put_progress(multi, :ticket_cost, ticket, %{usage: ticket.usage + delta}),
        else: multi
    end)
    |> Repo.transaction()

    Workers.release(job.worker_id)
    {:error, :already_recorded}
  end

  defp settled(%Job{}, _harness), do: {:error, :already_recorded}

  defp latest_run_usage(job_id) do
    Repo.one(
      from r in Forge.Jobs.Run,
        where: r.job_id == ^job_id,
        order_by: [desc: r.started_at, desc: r.inserted_at],
        limit: 1,
        select: r.usage
    ) || 0
  end

  defp arrived_commits(repo, lease, head) when is_binary(lease) and is_binary(head) do
    case Git.log(repo, lease, head) do
      {:ok, commits} ->
        commits |> Enum.take(20) |> Enum.map(&%{"sha" => &1.sha, "subject" => &1.subject})

      {:error, _unreadable} ->
        []
    end
  end

  defp arrived_commits(_repo, _lease, _head), do: []

  # The commit the run fetched and pushed from, which is what *arrived* is counted from. A result
  # carries it; a pause for an update (`kept_result/2`) carries only the kept commit, which
  # descends from it, so where the kept commit and the branch last met is the same commit — the
  # run's own work is on one side and what arrived on the other.
  defp lease_of(_repo, %{"lease" => lease}, _head) when is_binary(lease), do: lease

  defp lease_of(repo, %{"kept" => kept}, head) when is_binary(kept) and is_binary(head) do
    case Git.merge_base(repo, kept, head) do
      {:ok, base} -> base
      {:error, _unreadable} -> nil
    end
  end

  defp lease_of(_repo, _moved, _head), do: nil

  # Who pushed to the ticket's branch while the run went: the distinct actors of its `branch.pushed`
  # events since the job started, less the job's own (`docs/design/outside-work.md` § A job's push).
  # Another job's push on the same ticket is listed, as a `job` actor.
  defp pushers(%Ticket{id: ticket_id}, %Job{id: job_id} = job) do
    since = job.started_at || job.inserted_at
    own = %{"kind" => "job", "id" => job_id}

    from(e in Forge.Events.Event,
      where: e.ticket_id == ^ticket_id and e.type == "branch.pushed" and e.inserted_at >= ^since,
      order_by: [asc: e.seq],
      select: e.actor
    )
    |> Repo.all()
    |> Enum.reject(&(&1 == own))
    |> Enum.uniq()
  end

  # The branch moved while the run went (`docs/design/outside-work.md` § A job's push): nothing was
  # pushed, so there is nothing to continue from. The ticket sticks and says what arrived and where
  # the job's work is kept; a person decides.
  defp follow_up(ticket, job, %Result{branch_moved: %{} = moved}) do
    repo = ticket |> Tickets.project_of() |> Projects.repo_path()

    head =
      case Git.resolve(repo, "refs/heads/" <> ticket.branch) do
        {:ok, sha} -> sha
        {:error, _gone} -> nil
      end

    lease = lease_of(repo, moved, head)
    arrived = arrived_commits(repo, lease, head)

    extra = %{
      "job_id" => job.id,
      "outcome" => moved["outcome"],
      "lease" => lease,
      "kept" => moved["kept"],
      "head" => head,
      "arrived" => arrived,
      "pushers" => pushers(ticket, job)
    }

    Engine.stick(
      ticket,
      "the branch moved while #{job.state} ran; its work is kept aside",
      {:branch_moved, extra}
    )
  end

  defp follow_up(ticket, job, %Result{} = result) do
    outcome =
      if result.outcome == :converged,
        do: result.declared_outcome,
        else: Atom.to_string(result.outcome)

    case Engine.after_job(ticket, job, outcome) do
      {:ok, _ticket} ->
        :ok

      {:error, reason} ->
        Engine.stick(ticket, "could not continue after #{job.state}: #{inspect(reason)}")
    end
  end

  @doc """
  A command's steps as its page and the API draw them (`Forge.Jobs.Steps`): `{:steps, [step]}`,
  `{:unrecorded, :release}` for a machine whose release predates them, `{:unrecorded, :before}` for
  a command that ran before forge recorded steps.
  """
  @spec command_steps(String.t()) :: {:steps, [map()]} | {:unrecorded, :release | :before}
  defdelegate command_steps(job_id), to: Forge.Jobs.Steps, as: :read

  @doc "A command's log with each line's time: live while it runs, stored after (`Forge.Jobs.CommandLog`)."
  @spec command_log(Job.t(), keyword()) :: Forge.Jobs.CommandLog.t()
  defdelegate command_log(job, opts \\ []), to: Forge.Jobs.CommandLog, as: :read

  @doc "Marks a job whose runner died as finished with an error, then lets the engine decide."
  @spec fail(String.t(), term(), keyword()) :: {:ok, Job.t()} | {:error, term()}
  def fail(job_id, reason, opts \\ []) do
    case get!(job_id) do
      # A failure reported twice, or after the result: finished is finished, and a second
      # follow-up would run the engine — or wake a command's parent — over a job already done.
      %Job{status: :finished} -> {:error, :already_recorded}
      job -> fail_job(job, reason, opts)
    end
  end

  # What a start that failed says on the event that ended the job: the step (`session` or
  # `compaction`) and the reason, which the job page words (`docs/design/workflow-grammar-v1.md`
  # § How a return starts).
  defp put_start_failed(payload, nil), do: payload
  defp put_start_failed(payload, %{} = failed), do: Map.put(payload, "start_failed", failed)

  defp fail_job(job, reason, opts) do
    steps = opts[:steps]
    ticket = job.ticket_id && Tickets.get!(job.ticket_id)
    attrs = fail_attrs(job)

    Multi.new()
    |> Multi.update(:job, Job.progress_changeset(job, attrs))
    |> Runs.close(job.id, DateTime.utc_now(:second))
    |> Events.log(:event, "job.finished", :system, %{
      ticket_id: job.ticket_id,
      job_id: job.id,
      payload:
        %{"outcome" => attrs[:outcome], "reason" => inspect(reason)}
        |> put_start_failed(opts[:start_failed])
    })
    # A command that died at its fetch still shows where the time went (`Forge.Jobs.Steps`).
    |> Forge.Jobs.Steps.put(job, steps)
    |> Repo.transaction()
    |> case do
      {:ok, %{job: job}} ->
        Tokens.revoke_for_job(job.id)
        Workers.release(job.worker_id)
        if job.kind == :command, do: Forge.Jobs.Lines.drop_later(job.id)
        # A conversation has no engine to continue: it failed, and a person decides what next.
        # On the kind, not on "does it have a ticket" — a *ticket* chat has one, so that guard
        # sent every failed ticket chat into `Engine.after_job`, which has no workflow job to move on from
        # and logs `job.orphaned`. The note names this as the failure mode to guard against; the
        # comment here was right and the condition under it was not.
        if job.kind == :workflow and ticket do
          follow_up(ticket, job, %Result{status: :finished, outcome: :error})
        end

        # A command that failed is finished all the same: its batch is looked at as for any other.
        if job.kind == :command, do: Commands.follow_up(job)

        Events.notify_changed(job)
        {:ok, job}

      {:error, step, reason, _} ->
        {:error, {step, reason}}
    end
  end

  @doc """
  Ends a job whose terminal message — a result, a failure, a hibernation — the platform could not
  store, so that it is not left `running` for good (ticket 88).

  A worker forgets a message the moment it is answered, whatever the answer was
  (`ForgeWorker.Link.handle_reply/3`), so a refusal is final: nothing re-sends it, and the job
  would stay `running` until its machine rejoined without it. This finishes the job as `:error`,
  closes its run, logs why, revokes its token and lets its machine go; a command's batch is looked
  at as for any failure, and a workflow job's ticket **sticks for a person** with the refused
  fields in its reason. `reason` is what refused it, as `{step, changeset}` or any term, and is
  described in plain words for the person and left to the log verbatim.

  **What the message reported is still recorded** when the caller hands in its `harness` map: the
  run's usage on the run, the job and (for a workflow job) the ticket, its turns on the job, and
  the Codex login it refreshed (`Credentials.put_renew/3`) — a refreshed refresh token that is
  dropped leaves the next run on that login with one that no longer works.

  **Only a workflow or command job that is `running` on `worker_id`, read again under the row's
  lock**: a finished job is `Forge.Jobs.fail/3`'s `:already_recorded`, a re-queued one will run
  again, and a job that is not that worker's is none of its business. The caller has already
  checked `owns` (`ForgeWeb.WorkerChannel`); this checks it once more, because the row may have
  changed since. **Written with `update_all`, not `progress_changeset/2`**: the refusal may come
  from the row's own fields, which would refuse this write too. A conversation is left as it is —
  a person is watching it and can close it.

  Returns `:ok` once the job is ended, and `:ignored` when it was not this to end.
  """
  @spec abandon(String.t(), String.t(), String.t(), term(), map() | nil) :: :ok | :ignored
  def abandon(job_id, worker_id, message, reason, harness \\ nil) do
    now = DateTime.utc_now(:second)
    why = describe_refusal(reason)
    harness = Swap.netted_result(job_id, %{"harness" => harness})["harness"]
    figure = Runs.figure(harness)

    Multi.new()
    |> Multi.run(:job, fn repo, _changes ->
      case repo.one!(from j in Job, where: j.id == ^job_id, lock: "FOR UPDATE") do
        %Job{status: :running, worker_id: ^worker_id, kind: kind} = job
        when kind in [:workflow, :command] ->
          {:ok, job}

        _not_this_to_end ->
          {:error, :ignored}
      end
    end)
    |> Multi.update_all(
      :ended,
      fn %{job: job} -> from(j in Job, where: j.id == ^job.id) end,
      set: [status: :finished, outcome: :error, finished_at: now],
      inc: [usage: figure.usage, turns: turns_of(harness)]
    )
    |> Multi.merge(fn %{job: job} ->
      Multi.new()
      # Before the run is closed: a login is handed back by a run that is still live
      # (`Credentials.put_renew/3` judges the run it is on), as in `record/3`.
      |> Credentials.put_renew(job, harness && harness["credential_return"])
      |> Runs.close(job.id, now, figure)
      |> put_spend(job, figure.usage)
      |> Events.log(:event, "job.finished", :system, %{
        ticket_id: job.ticket_id,
        job_id: job.id,
        payload: %{
          "outcome" => "error",
          "reason" => "forge could not record the worker's #{message}: #{why}"
        }
      })
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{job: job}} ->
        ended_unrecorded(get!(job.id), message, why)
        :ok

      # The refusal above, or a write that failed too: nothing was ended, and the caller keeps the
      # error it had.
      {:error, _step, _reason, _changes} ->
        :ignored
    end
  end

  # What the refused message reported is still what the run spent: the job's and the ticket's
  # counts (a command has no ticket cost), and the run's own figure above. Neither write can be
  # the one that refused the message — they are `update_all` increments, not a changeset.
  defp turns_of(%{"turns" => turns})
       when is_integer(turns) and turns > 0 and turns <= 2_147_483_647,
       do: turns

  defp turns_of(_harness), do: 0

  defp put_spend(multi, %Job{kind: :workflow, ticket_id: ticket_id}, usage) when usage > 0 do
    Multi.update_all(
      multi,
      :ticket_spend,
      from(t in Ticket, where: t.id == ^ticket_id),
      inc: [usage: usage]
    )
  end

  defp put_spend(multi, _job, _usage), do: multi

  defp ended_unrecorded(job, message, why) do
    Tokens.revoke_for_job(job.id)
    Workers.release(job.worker_id)

    if job.kind == :command do
      Forge.Jobs.Lines.drop_later(job.id)
      Commands.follow_up(job)
    else
      stick_unrecorded(job, message, why)
    end

    Events.notify_changed(job)
  end

  # Only a ticket still waiting on this job's state: one cancelled, stuck already or moved on by a
  # person is not made stuck again for a job that no longer decides anything.
  defp stick_unrecorded(job, message, why) do
    case job.ticket_id && Tickets.get!(job.ticket_id) do
      %Ticket{status: :active, state: state} = ticket when state == job.state ->
        Engine.stick(
          ticket,
          "forge could not record #{job.state}'s #{message}: #{why}. The job's run is over; " <>
            "run the state again or decide"
        )

      _moved_on ->
        :ok
    end
  end

  # What a person can read of a changeset forge refused: the fields and what was wrong with them.
  defp describe_refusal({_step, %Ecto.Changeset{} = changeset}), do: describe_refusal(changeset)

  defp describe_refusal(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {message, _opts} -> message end)
    |> Enum.map_join("; ", fn {field, messages} ->
      "#{field} #{messages |> List.wrap() |> Enum.map_join(", ", &to_string_safe/1)}"
    end)
  end

  defp describe_refusal(_other), do: "it hit an error, which the platform's log has"

  defp to_string_safe(value) when is_binary(value), do: value
  defp to_string_safe(value), do: inspect(value)

  defp fail_attrs(%Job{kind: :chat}),
    do: %{status: :finished, finished_at: DateTime.utc_now(:second)}

  defp fail_attrs(%Job{}),
    do: %{status: :finished, outcome: :error, finished_at: DateTime.utc_now(:second)}

  # Only for a run that ended. A waiting job's `out/proposals/` is still there when it resumes
  # and would be collected again, so recording now would put the same proposal in as a second
  # version of itself for every question the job stopped on.
  #
  # **And not for a run that ended in `error`.** Its proposals were written beside work that was
  # thrown away — a refinement that did not parse, say — so they point at scope nobody was shown,
  # and a person was asked to decide them anyway. They are named in an event rather than dropped
  # in silence, and a run of the state again proposes afresh (`ticket-proposals.md` § A failed
  # job proposes nothing).
  defp put_proposals(multi, job, %Result{status: :finished, outcome: :error} = result) do
    names = Enum.sort(Map.keys(result.proposals) ++ Map.keys(result.invalid_proposals))

    if names == [] do
      multi
    else
      Events.log(multi, :proposals_withheld, "proposals.withheld", :system, %{
        ticket_id: job.ticket_id,
        job_id: job.id,
        payload: %{"files" => names, "reason" => "the job ended in error"}
      })
    end
  end

  defp put_proposals(multi, job, %Result{status: :finished} = result) do
    Proposals.put_from_result(multi, job, result.proposals, result.invalid_proposals)
  end

  defp put_proposals(multi, _job, %Result{}), do: multi

  # A document arrives under the name on disk whether its state declared it `deck.md` or
  # `deck.md!`; the state's declaration is what says which kind it is recorded under, and the
  # presentation kind is what every surface reads to draw it `VIEW ONLY` with no approval slot
  # (`docs/design/workflow-grammar-v1.md` § Semantics).
  defp put_documents(multi, ticket, job, %Result{documents: documents}) do
    presentations = job |> spec() |> Spec.presentation_outputs() |> MapSet.new()

    Enum.reduce(documents, multi, fn {name, document}, multi ->
      kind = if MapSet.member?(presentations, name), do: :presentation, else: :document

      Artifacts.put_version(multi, {:doc, name}, ticket.id, name, kind, {:job, job.id}, %{
        content: document.raw
      })
    end)
  end

  # A finished run's groups of files; a waiting one's are still in its `out/` for the resume.
  defp put_blobs(multi, ticket, job, %Result{status: :finished} = result),
    do: Blobs.put(multi, ticket.id, job, spec(job), result)

  defp put_blobs(multi, _ticket, _job, %Result{}), do: multi

  # The transcript is in the store before the worker sends its result: it uploaded it with a
  # token for exactly that key. What crosses the wire is the key, and the platform asks the
  # store what it holds rather than trusting a size or a hash the worker reported.
  #
  # A transcript that never arrived is logged and skipped rather than failing the job. The
  # documents and the outcome are the contract; the conversation never was.
  # Only one of this job's own keys (`Storage.Key.job?/2`): the worker names the key, and one it
  # names from somewhere else — another project's transcript, a seed — would be recorded on this
  # ticket as this job's, readable by everyone who can read the ticket.
  defp put_transcript(multi, ticket, job, result),
    do:
      put_transcript(
        multi,
        ticket.id,
        "transcript-#{job.state}-#{job.attempt}.jsonl",
        job,
        result
      )

  @doc """
  Records a run's transcript as a version of `name` in `scope` — a ticket's id, or `{:job, id}` for
  a conversation, which has no ticket of its own to hold it — when the result names one that is the
  job's own key. One version a run: a conversation's transcript is a version each time its process
  ends (`docs/design/storage.md` § Retention and archiving: the line a swept job draws links them, or
  says the archive packed or removed them).
  """
  @spec put_transcript(
          Multi.t(),
          String.t() | {:job, String.t()},
          String.t(),
          Job.t(),
          Result.t()
        ) ::
          Multi.t()
  def put_transcript(multi, scope, name, job, %Result{transcript: key}) when is_binary(key) do
    case Storage.Key.job?(key, job.id) && Storage.stat(key) do
      false ->
        Logger.warning("job #{job.id} reported transcript #{key}, which is not one of its keys")
        multi

      {:ok, %{hash: hash}} ->
        attrs = %{blob_uri: Storage.uri(key), content_hash: hash}
        Artifacts.put_version(multi, :transcript, scope, name, :blob, {:job, job.id}, attrs)

      {:error, reason} ->
        Logger.warning("job #{job.id} reported transcript #{key}: #{inspect(reason)}")
        multi
    end
  end

  def put_transcript(multi, _scope, _name, _job, %Result{}), do: multi

  # A finished job that produces the changeset gets the branch head recorded as a version,
  # so an approval of `changeset` attaches to an exact commit.
  # **A run whose branch moved under it records no changeset**: the head is someone else's, and the
  # job's own work is kept aside (`follow_up/3` sticks the ticket and says where).
  defp put_changeset(multi, _ticket, _job, %Result{branch_moved: %{}}), do: multi

  defp put_changeset(multi, ticket, job, %Result{status: :finished}) do
    spec = spec(job)

    # The same predicate the worker decides to commit on (`ForgeWorker.Link`): a state that does
    # not promise the diff of its branch neither pushes one nor has one recorded.
    if Spec.changeset?(spec) do
      repo_path = ticket |> Tickets.project_of() |> Projects.repo_path()

      case Git.resolve(repo_path, "refs/heads/" <> ticket.branch) do
        {:ok, head} ->
          multi
          |> Artifacts.put_changeset(:changeset, ticket.id, {:job, job.id}, head)
          |> put_base(ticket, repo_path, head)

        {:error, reason} ->
          Multi.error(multi, :changeset, reason)
      end
    else
      multi
    end
  end

  defp put_changeset(multi, _ticket, _job, _result), do: multi

  # **The base follows an integration** (`docs/design/workflow-grammar-v1.md` § Merging). A
  # changeset whose commit has merged the default branch would otherwise be diffed against a base
  # from before every other ticket's work since, and show all of it as this ticket's. So the base
  # moves to where the commit and the default branch's head last met — when that is past the base,
  # which it is only once the branch has the default branch's later history in it.
  #
  # **Public because an update step moves the base the same way** (`Forge.Engine`): `tip` is then the
  # default branch's head it merged or met, which the base follows rather than a head read again.
  @doc false
  @spec put_base(Multi.t(), Ticket.t(), String.t(), String.t(), String.t() | nil) :: Multi.t()
  def put_base(multi, %Ticket{base_commit: base} = ticket, repo_path, head, tip \\ nil) do
    default = Projects.get!(ticket.project_id).default_branch

    with {:ok, tip} <- tip_or_resolve(tip, repo_path, default),
         {:ok, met} when met != base <- Git.merge_base(repo_path, head, tip),
         true <- Git.ancestor?(repo_path, base, met) do
      multi
      |> Multi.update(:base, Ticket.base_changeset(ticket, %{base_commit: met}))
      |> Events.log(:base_event, "ticket.base_moved", :system, %{
        ticket_id: ticket.id,
        payload: %{"from" => base, "to" => met}
      })
    else
      _unmoved -> multi
    end
  end

  defp tip_or_resolve(nil, repo_path, default),
    do: Git.resolve(repo_path, "refs/heads/" <> default)

  defp tip_or_resolve(tip, _repo_path, _default), do: {:ok, tip}

  # **A newer session is recorded, so the older ones go** (`Forge.Archiving.Sessions`): after the
  # commit, never inside it, and never a reason for the reply to fail — what it cannot delete the
  # daily run does.
  defp pruned({:ok, _job} = reply, job_id) do
    Forge.Archiving.Sessions.after_record(job_id)
    reply
  end

  defp pruned(reply, _job_id), do: reply

  # What any run adds to its job, however it ended.
  defp accounting(job, %Result{} = result) do
    %{
      turns: job.turns + (result.harness["turns"] || 0),
      usage: job.usage + Runs.figure(result.harness).usage,
      harness_session_id: result.harness["session_id"] || job.harness_session_id,
      session_blob: session_blob(job, result.harness) || job.session_blob
    }
  end

  @doc """
  The session file a run or a turn reports it uploaded, as `jobs.session_blob` keeps it — its key,
  the version that wrote it and the session's running total when it did — or nil.

  The total is `session_cost_usd`, the harness's own figure, which carries everything the session
  had spent where `cost_usd` is only what that run did. It is kept for a worker that subtracts it
  from the next resume's total (`ForgeWorker.Job.Session.own_cost/3`): a current worker takes its
  baseline from the file instead (`ForgeWorker.Job.Dir.session_cost/3`).
  A worker that reports no `session_cost_usd` is an older one, whose `cost_usd` is the raw total.

  Only a key under the job's own prefix is taken: the worker names it, and a key elsewhere in the
  store would hand a later resume another job's session
  (`docs/design/claude-code-events.md` § Resume).
  """
  @spec session_blob(Job.t(), map()) :: map() | nil
  def session_blob(%Job{id: id}, %{"session_blob" => key} = harness) when is_binary(key) do
    if String.starts_with?(key, session_prefix(id)) and Storage.Key.validate(key) == {:ok, key} do
      blob = %{"key" => key, "version" => harness["version"]}

      case harness["session_cost_usd"] || harness["cost_usd"] do
        nil -> blob
        cost -> Map.put(blob, "cost_usd", cost)
      end
    end
  end

  def session_blob(%Job{}, _harness), do: nil

  # Everything a job's sessions are uploaded under; each assignment adds its own nonce, so a
  # resumed run never collides with the key an earlier run of the same job wrote.
  defp session_prefix(job_id), do: Storage.Key.job(job_id, "session-")

  defp progress_attrs(job, %Result{} = result) do
    base = accounting(job, result)

    case result.status do
      :waiting ->
        Map.put(base, :status, :waiting)

      :finished ->
        Map.merge(base, %{
          status: :finished,
          outcome: result.outcome,
          declared_outcome: result.declared_outcome,
          exhausted: Job.from_wire(result.exhausted),
          finished_at: DateTime.utc_now(:second)
        })
    end
  end

  defp result_payload(%Result{} = result) do
    payload = %{
      "outcome" => result.outcome,
      "declared_outcome" => result.declared_outcome,
      "reason" => result.reason,
      "exhausted" => Job.from_wire(result.exhausted),
      "killed" => Job.from_wire(result.killed),
      "exit_status" => result.exit_status,
      "questions" => Enum.map(result.questions, & &1.key),
      # **Without `credential_return`**: that is a login Codex refreshed, sealed under a key derived
      # from the worker's token hash, which is in this database. `Forge.Credentials.put_renew/3`
      # re-seals it with the Vault; an event payload, which the API serves to members and a backup
      # keeps, must not be where a live refresh token outlives it.
      "harness" => result.harness |> Map.delete("credential_return") |> json_safe(),
      "invalid_blobs" => result.invalid_blobs,
      # What was wrong with each document that did not parse, as text. The reason names them in
      # one line; this keeps each one's errors whole (`claude-code-events.md` § Naming the failure).
      "invalid" =>
        Map.new(result.invalid, fn {name, why} -> {name, ForgeCore.Error.to_text(why)} end)
    }

    # Beside the harness's report, where a person looks for why a job ended: the step that failed
    # to start the session, and why.
    put_start_failed(payload, Start.failed(result.harness))
  end

  @doc """
  What the platform refused of what `job` wrote, by name, with why: the documents that did not
  parse, from its latest `job.finished`. A refused document is not kept, so this is the only
  record of what was wrong with it — the reason a job ended `error` with nothing to show.
  """
  @spec refusals(Job.t()) :: %{String.t() => String.t()}
  def refusals(%Job{id: id}) do
    case Events.latest_for_job(id, "job.finished") do
      %Event{payload: %{"invalid" => invalid}} when is_map(invalid) -> invalid
      _none -> %{}
    end
  end

  @doc """
  The last thing `job`'s agent said, from its latest `job.harness.text`, or nil. What a reader
  reconstructing a job wants before its transcript, which is too large to read to find it.
  """
  @spec last_words(Job.t()) :: String.t() | nil
  def last_words(%Job{id: id}) do
    case Events.latest_for_job(id, "job.harness.text") do
      %Event{payload: %{"text" => text}} when is_binary(text) -> text
      _none -> nil
    end
  end

  @doc """
  What a waiting job waits for, in the order they are said: `:questions` (an open blocking question
  on its ticket) and `:access` (a request of its own that nobody has decided). The one source of
  *waiting for access* on every page (`docs/design/ui.md` § The job page).
  """
  @spec waiting_on(Job.t()) :: [:questions | :access]
  def waiting_on(%Job{status: :waiting} = job) do
    questions =
      if Artifacts.open_blocking_questions(job.ticket_id) != [], do: [:questions], else: []

    access = if Grants.open_request(job), do: [:access], else: []
    questions ++ access
  end

  def waiting_on(%Job{}), do: []

  @doc """
  Resumes a waiting job when nothing holds it any more — no blocking question open on its ticket and
  no request of its own undecided (`waiting_on/1`) — and leaves it alone otherwise. What answering a
  question and deciding a request both call, so that neither resumes a job the other still holds.
  """
  @spec resume_unblocked(Job.t(), keyword()) :: :ok | {:error, term()}
  def resume_unblocked(job, opts \\ [])

  def resume_unblocked(%Job{status: :waiting} = job, opts) do
    if waiting_on(job) == [] do
      with {:ok, _job} <- resume(job, opts), do: :ok
    else
      :ok
    end
  end

  def resume_unblocked(%Job{}, _opts), do: :ok

  @doc "Resumes a waiting job once its blocking questions are answered: back to pending."
  @spec resume(Job.t(), keyword()) :: {:ok, Job.t()} | {:error, term()}
  def resume(job, opts \\ [])

  def resume(%Job{status: :waiting} = job, opts) do
    payload = if access = opts[:access], do: %{"access" => access}, else: %{}

    Multi.new()
    |> Multi.update(:job, Job.progress_changeset(job, %{status: :pending}))
    |> Events.log(:event, "job.resumed", :system, %{
      ticket_id: job.ticket_id,
      job_id: job.id,
      payload: payload
    })
    |> Repo.transaction()
    |> case do
      {:ok, %{job: job}} -> {:ok, job}
      {:error, _step, reason, _} -> {:error, reason}
    end
  end

  @doc """
  Records that a job committed its work and stopped. `commit` is where that work is on the
  ticket branch; resuming reconstructs from the branch and the manifest, never from the
  conversation (`docs/decisions.md`). A workflow job is put back to `pending` to be resumed; a
  conversation, which a person resumes, goes `hibernated`.
  """
  @spec hibernate(String.t(), String.t() | nil, String.t() | nil, map() | nil, String.t() | nil) ::
          {:ok, Job.t()} | {:error, term()}
  def hibernate(job_id, commit, reason, result \\ nil, kept \\ nil),
    do: job_id |> do_hibernate(commit, reason, result, kept) |> pruned(job_id)

  defp do_hibernate(job_id, commit, reason, result, kept) do
    job = get!(job_id)
    # What a swap of this run's credential already counted is not counted again.
    result = Swap.netted_result(job.id, result)

    cond do
      # A re-sent report, about a job hibernated before a workflow job's hibernation re-queued it.
      # Since then the channel drops a re-sent one for a job back in the queue
      # (`WorkerChannel.still_its/3`) and a conversation never comes here (`Conversations.ended/4`),
      # so this is for rows from before, and for a direct call.
      job.status == :hibernated ->
        {:ok, job}

      # A job ended under the worker — its ticket cancelled (`Engine.cancel/2`) — whose machine is
      # only now saying it stopped. Recording it would make a cancelled ticket's job resumable
      # again; what the run spent is settled and the machine released instead.
      job.status == :finished ->
        settled(job, (result || %{})["harness"])
        {:ok, job}

      # **A pause that kept the run's work is the end of the run**: the branch had moved under it,
      # so the resume would believe edits are in a tree that does not hold them and end `done`
      # without them. It is recorded as the stop a result makes — the ticket sticks, naming where
      # the work is kept — and a person decides (`docs/design/outside-work.md` § A job's push).
      is_binary(kept) and job.kind == :workflow ->
        complete(job_id, kept_result(result, kept))

      # **The run stopped because it asked for access** (`Forge.Operator.request_access/2` cancels
      # it, so the worker reports it hibernated, not finished): the same park as a result's, which
      # keeps the session, the spend and the turns and lets the machine go. Without it the resume
      # had no session to resume on and the run's tokens counted against neither the job nor the
      # ticket's cap. **Whether the request is still open does not matter**: a person who decided it
      # before this report arrived has resumed nothing (the job was still running), and the park
      # sends it back to the queue told how it was decided (`park_for_access/3`).
      access_stop?(job, result) ->
        park_for_access(job, job.ticket_id && Tickets.get!(job.ticket_id), access_result(result))

      true ->
        hibernate_running(job, commit, reason, result)
    end
  end

  defp access_stop?(%Job{kind: :workflow, status: :running} = job, %{} = result),
    do: map_size(result) > 0 and asked_in_this_run?(job)

  defp access_stop?(%Job{}, _result), do: false

  # Whether the run that is running asked for access: an `access.requested` after the run's
  # `job.started`, in the one sequence the events keep, whether or not the request has been decided
  # since. A request of an earlier run is before this run's start, and so is not this run's.
  defp asked_in_this_run?(%Job{id: id}) do
    latest = fn type ->
      Repo.one(from e in Event, where: e.job_id == ^id and e.type == ^type, select: max(e.seq))
    end

    case {latest.("access.requested"), latest.("job.started")} do
      {nil, _started} -> false
      {asked, started} -> asked > (started || 0)
    end
  end

  # The report of a run that was stopped as the figures it carried: finished with no outcome of its
  # own, as `kept_result/2` does, which is what `park_for_access/3` records.
  defp access_result(result) do
    base = Result.from_map(Map.put(result, "status", "finished"))
    %{base | status: :finished, outcome: nil, killed: nil, commit: nil, branch_moved: nil}
  end

  # What the pause would have reported had it ended: the run's own figures, no outcome of its own
  # and nothing pushed. `complete/2` gives such a result the outcome `:cancelled` that it gives a
  # worker's own moved park (`moved_without_outcome/1`), so the two cannot disagree.
  defp kept_result(result, kept) do
    base = Result.from_map(Map.put(result || %{}, "status", "finished"))

    %{
      base
      | status: :finished,
        outcome: nil,
        killed: nil,
        commit: nil,
        branch_moved: %{"lease" => nil, "kept" => kept, "remote" => nil, "outcome" => nil}
    }
  end

  # **A workflow job that hibernated goes back to the queue, to resume from its commit**; a
  # conversation would go dormant (`interrupted_status/1`) — an equivalent mutant today, since the
  # channel sends a chat's `hibernated` to `Conversations.ended/4` and nothing else calls this with
  # one; it is the one rule for "a run ended without an outcome" rather than a second copy of it.
  # A workflow job used to be set `hibernated` too, and nothing ever moved one on — the scheduler
  # places only `pending` jobs — so its ticket sat with no job running and nothing in the queue
  # saying so (`docs/design/worker-tier.md` § Hibernation and resume).
  defp hibernate_running(job, commit, reason, result) do
    # A login this run refreshed comes back with the report that ends it, as it does with a result
    # (`Forge.Credentials.put_renew/3`): a run that stops here and drops it leaves the next job a
    # refresh token that no longer works.
    returned = get_in(result || %{}, ["harness", "credential_return"])

    Multi.new()
    |> put_interrupted(job)
    |> Credentials.put_renew(job, returned)
    |> Runs.close(job.id, DateTime.utc_now(:second), nil, release_extension: true)
    |> Events.log(:event, "job.hibernated", {:job, job.id}, %{
      ticket_id: job.ticket_id,
      job_id: job.id,
      payload: %{"commit" => commit, "reason" => reason}
    })
    |> Repo.transaction()
    |> case do
      {:ok, %{job: job}} ->
        # The worker pushed before it said so, and a resume is a new assignment with a new
        # credential — for a conversation, a day's worth of one (`requeue/2`).
        Tokens.revoke_for_job(job.id)
        Events.notify_changed(job)
        {:ok, job}

      {:error, step, reason, _changes} ->
        {:error, {step, reason}}
    end
  end

  @doc """
  Puts a job back in the queue without recording a result: the run it was having is gone.
  Used when a worker rejoins without a job the platform believes it is running, and when a
  worker is lost or retired.

  **The run's git credential goes with it.** The next assignment mints its own, and the old one
  lives the job's whole time limit — a day, for a conversation — so a machine that is only
  partitioned, not gone, could otherwise go on pushing to the branch after its job was handed to
  somebody else. The same holds wherever a run stops without the job ending — `recover/0`,
  `hibernate/3`, a failed resume, a stop on a question — and each of them revokes it too.
  """
  @spec requeue(String.t(), atom()) :: {:ok, Job.t()} | {:error, term()}
  def requeue(job_id, reason) do
    job = get!(job_id)

    Multi.new()
    |> put_interrupted(job)
    |> Runs.close(job.id, DateTime.utc_now(:second), nil, release_extension: true)
    |> Events.log(:event, "job.interrupted", :system, %{
      ticket_id: job.ticket_id,
      job_id: job.id,
      payload: %{"reason" => to_string(reason)}
    })
    |> Repo.transaction()
    |> case do
      {:ok, %{job: job}} ->
        Tokens.revoke_for_job(job.id)
        # A command that runs again keeps its id, so its new run's lines from the first would be
        # dropped as ones already held, and the page would show the lost run's output.
        if job.kind == :command, do: Forge.Jobs.Lines.drop(job.id)
        Events.notify_changed(job)
        lost_reply(job)
        {:ok, job}

      {:error, step, reason, _changes} ->
        {:error, {step, reason}}
    end
  end

  # A conversation whose machine is gone may have been in the middle of answering: if the
  # person's message is its last word, or its reply was cut off before its turn ended, it is now
  # waiting on them, and a step's is a queue item they are told about
  # (`Forge.Push.lost_reply/1`). After the commit, as every push is.
  defp lost_reply(%Job{kind: :chat} = chat), do: Forge.Push.lost_reply(chat)
  defp lost_reply(%Job{}), do: :ok

  @doc "Jobs a worker is supposed to be running."
  @spec running_on(String.t()) :: [Job.t()]
  def running_on(worker_id),
    do: Repo.all(from j in Job, where: j.worker_id == ^worker_id and j.status == :running)

  @doc """
  On boot: the work a previous node left `running` that no machine can ever report on — on a
  worker row that is `destroyed`, or on none (a deleted row nils `worker_id`) — is dealt with. A
  job is re-queued — its spec still holds and nothing is watching it. A conversation is **not**:
  it loses its machine and waits for its person.

  **Every other running job is left exactly as it is**, its credential and its open run with it
  (`docs/design/worker-channel.md` § A platform restart). Its machine is still running it, and
  says so at its rejoin, seconds after the node is up: listed, the job runs on; not listed, the
  rejoin re-queues it; never back, the unreachable sweep does. This used to re-queue everything,
  and every rejoin after a deploy was then told to cancel the runs the platform had just given up
  on — every run in flight thrown away by every restart.

  Re-queueing a chat would mean every platform restart silently starting conversations nobody is
  in, each taking a slice and spending the day's allowance on a greeting nobody reads. A chat has
  a person in it, and the person decides when it resumes — `docs/design/conversations.md`
  § Lifetime.
  """
  @spec recover() :: non_neg_integer()
  def recover do
    jobs =
      Repo.all(
        from j in Job,
          left_join: w in Forge.Workers.Worker,
          on: w.id == j.worker_id,
          where: j.status == :running and (is_nil(w.id) or w.status == :destroyed)
      )

    Enum.each(jobs, fn job ->
      {:ok, %{job: interrupted}} =
        Multi.new()
        |> put_interrupted(job)
        |> Runs.close(job.id, DateTime.utc_now(:second), nil, release_extension: true)
        |> Events.log(:event, "job.interrupted", :system, %{
          ticket_id: job.ticket_id,
          job_id: job.id
        })
        |> Repo.transaction()

      # Whatever machine was running it may still be up and reachable; see `requeue/2`.
      Tokens.revoke_for_job(job.id)
      Events.notify_changed(job)
      lost_reply(interrupted)
    end)

    Commands.recover()
    length(jobs)
  end

  @doc """
  What a running job becomes when the run under it is gone: pending for a job, hibernated for a
  conversation.

  `:hibernated` already means "stopped without an outcome" and is already excluded from
  `Workers.promised/1`, so a conversation without its machine neither schedules itself nor counts
  against a worker.
  """
  @spec interrupted_status(Job.t()) :: :pending | :hibernated | :waiting
  def interrupted_status(%Job{kind: :chat}), do: :hibernated

  # **A workflow job whose run ended while it had a request for access open is waiting for it**, not
  # queued: the platform's rule decides, and not the race between the run's report and the request
  # (`docs/design/tokens.md` § A job's access). This is the one place that chooses `:waiting` over
  # `:pending` for it; `Operator.grant_access/4` and `refuse_access/3` resume it.
  def interrupted_status(%Job{} = job),
    do: if(Grants.open_request(job), do: :waiting, else: :pending)

  # Sets what a run's ending makes of the job (`interrupted_status/1`) **under the job's row lock**:
  # a person's decision of its request takes the same lock, so the request is read as it is when
  # the status is written and not as it was before. Read before, a decision that landed between
  # left a job `:waiting` for a request nobody could now decide, and nothing resumed it.
  defp put_interrupted(multi, %Job{id: id} = job) do
    multi
    |> Multi.run(:interrupted_lock, fn repo, _changes ->
      {:ok, repo.one!(from j in Job, where: j.id == ^id, lock: "FOR UPDATE", select: j.id)}
    end)
    |> Multi.update(:job, fn _changes ->
      Job.progress_changeset(job, %{status: interrupted_status(job)})
    end)
  end

  # -- filesystem -----------------------------------------------------------------------------

  # Worktrees and build directories belong to the worker now: it snapshots them from its seed
  # and throws them away, and the platform has no disk they live on. What is left here is the
  # job directory root the platform still uses for its own scratch space.
  @spec data_dir() :: String.t()
  def data_dir, do: Path.expand(config(:data_dir, "tmp/forge"))

  @doc false
  def config(key, default),
    do: Forge.Config.get_env(__MODULE__, []) |> Keyword.get(key, default)
end
