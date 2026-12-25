defmodule Forge.Tickets do
  @moduledoc """
  Tickets: admission pins the project's workflow at the base commit, creates the branch,
  records the ticket body as the `ticket` artifact, and creates the first job.
  """

  import Ecto.Query, only: [from: 2, subquery: 1, union_all: 2]

  alias Ecto.Multi
  alias Forge.{Artifacts, Events, Git, Jobs, Projects, Repo, TicketTypes}
  alias Forge.Git.Reader
  alias Forge.Jobs.Job
  alias Forge.Projects.Project
  alias Forge.Tickets.Ticket
  alias ForgeCore.Workflow
  alias ForgeCore.Workflow.Parser

  require Forge.Tickets.Ticket

  # The largest number a ticket can have: its column is a 32-bit integer.
  @max_number ForgeCore.Proposal.max_ticket_number()

  @doc """
  Admits a ticket to `project`. `attrs` needs `:title`; `:body` and `:ticket_type` are optional.
  Reads and validates the type's workflow at the head of the default branch — the single
  `.forge/workflow.yml`, or `.forge/workflows/<type>.yml` (`docs/design/ticket-types.md`) — then
  in one transaction allocates the number under a lock on the project row, records the ticket and
  its body, creates the first pending job, and last creates the branch, so a failure leaves
  neither a row nor a branch behind. `actor` is a `Forge.Actor`: `{:user, id}`, `{:user, id, {:via, token_id, name}}`, `{:api, id, name}` or `:system`.
  """
  @spec admit(Project.t(), map(), Events.actor()) :: {:ok, Ticket.t()} | {:error, term()}
  def admit(%Project{} = project, attrs, actor \\ :system) do
    with {:ok, prepared} <- prepare_for(project, attrs) do
      Multi.new()
      |> put_admit(prepared, project, attrs, actor)
      |> Repo.transaction()
      |> case do
        # A ticket admitted as outside work was updated with its take-over after it was inserted,
        # and the one returned is the one that says so.
        {:ok, changes} ->
          ticket = Map.get(changes, :taken, changes.ticket)
          Events.notify(ticket.id)
          {:ok, ticket}

        {:error, :milestone, :milestone, _changes} ->
          {:error, :milestone}

        # What the ticket would wait on, and a dependency that is not the project's: said as they
        # are, not wrapped in the step.
        {:error, :dependencies, reason, _changes} ->
          {:error, reason}

        {:error, step, reason, _changes} ->
          {:error, {step, reason}}
      end
    end
  end

  # An outside admission names its commit; every other reads the default branch's head.
  defp prepare_for(project, %{outside_work: true} = attrs),
    do: prepare_outside(project, Map.get(attrs, :ticket_type), Map.get(attrs, :start_commit))

  defp prepare_for(project, attrs), do: prepare_admission(project, Map.get(attrs, :ticket_type))

  # A full commit id, sha-1 or sha-256, in lower-case hex and nothing else. Not a name, which a
  # branch of that spelling could shadow; not an abbreviation; and nothing with a dash in front.
  @start_commit ~r/\A[0-9a-f]{40}([0-9a-f]{24})?\z/

  @doc """
  What `put_admit/5` needs to admit a ticket **as outside work from `start`**
  (`docs/design/outside-work.md` § Outside work): `prepare_admission/3` read at that commit, and
  the base the change is measured from, which is where the start meets the default branch.

  `start` is checked in this order, and the first failure is the answer: it is a full commit id
  (`@start_commit`); it resolves to a commit in the project's repository (`Forge.Git.resolve/2`,
  the same lookup that cuts the branch below); some ref contains it (`Forge.Git.reachable?/2`); it
  shares history with the default branch. `start` nil is the default branch's head, which is an
  ordinary admission with the name taken over on it. Refused as `{:bad_start_commit, reason}` with
  `:not_a_commit_id`, `:unknown` or `:no_common_history`, and a workflow that is missing,
  unparsed or typeless at it as any admission refuses.
  """
  @spec prepare_outside(Project.t(), term(), term()) :: {:ok, map()} | {:error, term()}
  def prepare_outside(%Project{} = project, ticket_type, nil),
    do: prepare_admission(project, ticket_type)

  def prepare_outside(%Project{} = project, ticket_type, start) do
    repo = Projects.repo_path(project)

    with {:ok, sha} <- start_commit(repo, start),
         {:ok, prepared} <- prepare_admission(project, ticket_type, at: sha),
         {:ok, base} <- meeting(repo, project, sha) do
      {:ok, Map.put(prepared, :base_commit, base)}
    end
  end

  defp start_commit(repo, start) when is_binary(start) do
    if Regex.match?(@start_commit, start) do
      with {:ok, sha} <- Git.resolve(repo, start),
           true <- Git.reachable?(repo, sha) do
        {:ok, sha}
      else
        _unknown -> {:error, {:bad_start_commit, :unknown}}
      end
    else
      {:error, {:bad_start_commit, :not_a_commit_id}}
    end
  end

  defp start_commit(_repo, _start), do: {:error, {:bad_start_commit, :not_a_commit_id}}

  # Where the start meets the default branch: the commit the change is measured from, so that
  # work under the start that the default branch has not taken in is part of it.
  defp meeting(repo, project, start) do
    with {:ok, head} <- Git.resolve(repo, project.default_branch),
         {:ok, base} <- Git.merge_base(repo, head, start) do
      {:ok, base}
    else
      {:error, {:unknown_ref, _ref}} = error -> error
      {:error, _no_base} -> {:error, {:bad_start_commit, :no_common_history}}
    end
  end

  @doc """
  Everything `put_admit/5` needs from the repository, read before any transaction opens: the
  workflow of `ticket_type` — nil for the single file, or for the one type a directory holding
  one implies — with its imports resolved, and the type it was read as.

  Split out so a caller that admits a ticket *as part of something else* can compose the
  admission into its own `Ecto.Multi` — `Forge.Proposals.accept/4` does, because accepting a
  proposal and recording the decision have to commit together or not at all. Kept outside the
  transaction so `admit/3`'s error shape is unchanged: a workflow that does not parse still
  comes back as `{:error, [%ForgeCore.Error{}]}` rather than as a failed Multi step.
  """
  @spec prepare_admission(Project.t(), term(), keyword()) :: {:ok, map()} | {:error, term()}
  def prepare_admission(project, ticket_type \\ nil, opts \\ [])

  # A form sends an empty string for a select left alone; that is no type named, not a type
  # called "". Anything but a string is not a type's name at all — refused here, once, rather
  # than reaching a sentence that interpolates it.
  def prepare_admission(%Project{} = project, "", opts),
    do: prepare_admission(project, nil, opts)

  def prepare_admission(%Project{} = project, ticket_type, opts)
      when is_nil(ticket_type) or is_binary(ticket_type),
      do:
        prepare(
          project,
          &TicketTypes.for_admission(&1, ticket_type, &2),
          Keyword.get(opts, :at)
        )

  def prepare_admission(%Project{}, _ticket_type, _opts),
    do: {:error, {:invalid_ticket_type, :not_a_name}}

  @doc """
  What `Forge.Engine.repin/2` pins: `ticket`'s own type, read at the default branch's head — or,
  with `at: sha`, at that commit, which is what an update step passes: the commit it brought the
  code up to, so the code and the workflow come from one commit. A type whose file is gone refuses
  rather than guessing which type the ticket is now.
  """
  @spec prepare_repin(Project.t(), Ticket.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def prepare_repin(%Project{} = project, %Ticket{ticket_type: ticket_type} = ticket, opts \\ []) do
    with {:ok, prepared} <-
           prepare(
             project,
             fn layout, _releases -> TicketTypes.for_repin(layout, ticket_type) end,
             Keyword.get(opts, :at)
           ) do
      {:ok, keep_release(prepared, Forge.ReleaseTickets.release?(ticket))}
    end
  end

  # **A ticket is a release, or not, for life**, as it keeps its type (`docs/design/ticket-types.md`
  # § Releases). The file read now may say otherwise — a project that sets the flag on a type whose
  # tickets were admitted the ordinary way — and re-pinning, which any member may do, must not turn
  # a ticket into the project's open release or take one out of it. Only the flag is held: the rest
  # of the definition is the file's.
  # The struct is left as the file read, because nothing re-pinning does reads its `release`; the
  # pin is the map, and that is what every later read builds the struct from.
  defp keep_release(%{yaml_map: map} = prepared, true),
    do: %{prepared | yaml_map: Map.put(map, "release", true)}

  defp keep_release(%{yaml_map: map} = prepared, false),
    do: %{prepared | yaml_map: Map.delete(map, "release")}

  @doc """
  What `Forge.ReleaseTickets.start/3` admits: the type that sets `release: true`, read as
  `prepare_admission/2` reads one, or why the project has no release
  (`docs/design/ticket-types.md` § Releases).
  """
  @spec prepare_release(Project.t()) :: {:ok, map()} | {:error, term()}
  def prepare_release(%Project{} = project),
    do: prepare(project, &TicketTypes.for_release/2)

  # `select` is given the layout and the names of the types that set `release: true`.
  #
  # What is pinned is the definition with its imports resolved, not the file's own text: a
  # ticket's workflow is read back with no repository to read a library from
  # (`docs/design/ticket-types.md` § Imports).
  defp prepare(project, select, at \\ nil) do
    repo = Projects.repo_path(project)

    with {:ok, base} <- at_or_default(repo, project, at),
         {:ok, layout} <- TicketTypes.layout(repo, base) do
      # One `cat-file --batch` for everything the definition names, rather than a `show` each.
      Reader.with_reader(repo, &select_and_load(&1, repo, base, layout, select))
    end
  end

  defp select_and_load(reader, repo, base, layout, select) do
    with {:ok, ticket_type, path} <- select.(layout, releases(reader, base, layout)),
         {:ok, workflow, flat} <- load(reader, base, path) do
      {:ok,
       %{repo: repo, base: base, workflow: workflow, yaml_map: flat, ticket_type: ticket_type}}
    end
  end

  defp at_or_default(repo, project, nil), do: Git.resolve(repo, project.default_branch)
  defp at_or_default(_repo, _project, sha), do: {:ok, sha}

  defp entries(%{form: :single}, true), do: [%{name: nil, path: TicketTypes.single_path()}]
  defp entries(%{form: :single}, false), do: []
  defp entries(%{form: :types, types: types}, _single), do: types

  # The names of the types whose file says `release: true`, read from the file's own YAML so that
  # a release that does not validate is still known to be one. A file that cannot be read is not.
  defp releases(_reader, _base, %{form: :single}), do: []

  defp releases(reader, base, %{form: :types, types: types}) do
    for %{name: name, path: path} <- types,
        {:ok, yaml} <- [workflow_yaml(reader, base, path)],
        Parser.declares_release?(yaml),
        do: name
  end

  defp parsed(reader, base, path, yaml) do
    case parse(reader, base, path, yaml) do
      {:ok, workflow, _flat} -> {:ok, workflow}
      {:error, reason} -> {:error, reason}
    end
  end

  defp load(reader, base, path) do
    with {:ok, yaml} <- workflow_yaml(reader, base, path), do: parse(reader, base, path, yaml)
  end

  # `.forge/workflow.yml` has no types, so it cannot be a release (`ForgeCore.Workflow.Validator`).
  defp parse(reader, base, path, yaml),
    do:
      Parser.load(
        yaml,
        [single_file: path == TicketTypes.single_path()] ++ at_commit(reader, base)
      )

  @doc """
  Every ticket type the project's default branch declares, each with its workflow or why it has
  none — what the ticket form offers and the project page shows: the checks `admit/3` makes
  before it writes anything, run for every type at once so the form can say what is wrong before
  the operator types a title (`docs/design/ui.md` § Creating things). A new project fails them:
  its repository is empty, so there is no workflow. It is a moment, not a guarantee — the
  repository is a shared surface, and `admit/3` checks again. `form` is `:single` for the one
  `.forge/workflow.yml`, whose only entry is named nil, or `:types` for the directory; `not_types`
  is what the directory holds that is not a type, and why.

  Each type is parsed, so a broken one is shown broken beside the others rather than taking them
  down with it: one stray file must not stop every other type admitting.

  `single: false` leaves the single file out, unparsed, for a caller that wants only types — the
  backlog, which every assignment composes and which says nothing about a project without types.

  `at: sha` reads at that commit instead of resolving the default branch, for a caller that has
  resolved it already and reads something else from the same commit (`ForgeWeb.ProjectLive`).
  """
  @spec types(Project.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def types(%Project{} = project, opts \\ []) do
    repo = Projects.repo_path(project)

    with {:ok, base} <- tip(repo, project, opts),
         {:ok, layout} <- TicketTypes.layout(repo, base) do
      entries = entries(layout, Keyword.get(opts, :single, true))

      types =
        Reader.with_reader(repo, fn reader -> Enum.map(entries, &read_type(reader, base, &1)) end)

      {:ok, %{form: layout.form, types: types, not_types: layout.not_types}}
    end
  end

  # The commit to read: the one the caller already resolved (`at:`), so that a page drawing the
  # workflow and something else from the same branch draws both from one commit, or the default
  # branch's tip.
  defp tip(repo, project, opts) do
    case Keyword.get(opts, :at) do
      nil -> Git.resolve(repo, project.default_branch)
      sha -> {:ok, sha}
    end
  end

  # One type's file read once: its workflow or why it has none, and whether it sets `release: true`.
  defp read_type(reader, base, %{path: path} = entry) do
    case workflow_yaml(reader, base, path) do
      {:ok, yaml} ->
        entry
        |> Map.put(:workflow, parsed(reader, base, path, yaml))
        |> Map.put(:release, release?(entry, yaml))

      {:error, reason} ->
        entry |> Map.put(:workflow, {:error, reason}) |> Map.put(:release, false)
    end
  end

  # The single file (named nil) is never a release: it has no types, and validation refuses its
  # flag, so listing it as one would hide it from the form with a sentence about a release nobody
  # can start.
  defp release?(%{name: nil}, _yaml), do: false
  defp release?(_entry, yaml), do: Parser.declares_release?(yaml)

  @doc """
  What changed under `.forge/` on the project's default branch since `ticket` was pinned — the
  workflow, its prompts, its command scripts — as the head and the paths, or nil when nothing did.

  A ticket reads all of those at its pin for its whole life (`docs/design/workflow-grammar-v1.md`
  § Pinning), so a fix to `build.sh` that lands on the default branch never reaches a ticket
  already failing on the old one. The ticket page says so, beside the way to re-pin.
  """
  @spec drift(Ticket.t(), Project.t()) ::
          %{
            head: String.t(),
            paths: [String.t()],
            branch: String.t() | nil,
            skipped: %{code: String.t(), reason: String.t()} | nil
          }
          | nil
  def drift(
        %Ticket{workflow_commit: pinned, ticket_type: ticket_type} = ticket,
        %Project{} = project
      ) do
    repo = Projects.repo_path(project)

    # With the ticket's switch on a person's Re-pin and an update step read the ticket's own branch
    # (`docs/design/own-workflow.md` § When a change is read), so that is what the pin is compared
    # with, and the notice says so by naming the branch.
    {ref, branch} =
      if ticket.workflow_edits,
        do: {ticket.branch, ticket.branch},
        else: {project.default_branch, nil}

    # `head != pinned` is an equivalent mutant: the diff of a commit against itself is empty, and
    # an empty diff is nil too. It spares the second git call on the common case.
    with {:ok, head} when head != pinned <- Git.resolve(repo, ref),
         {:ok, paths} <- Git.changed_paths(repo, pinned, head, [".forge"], renames: false),
         [_ | _] = paths <- relevant_paths(paths, ticket_type) do
      %{head: head, paths: paths, branch: branch, skipped: skipped_repin(ticket)}
    else
      _none -> nil
    end
  end

  # Why the engine did not re-pin the ticket, when an update step left it on its old pin and nothing
  # has re-pinned it since: where the reason is the file's, a person's Re-pin would meet the same
  # refusal, and the notice says so
  # (`docs/design/workflow-grammar-v1.md` § Bringing the branch up to date). Newest visit that
  # skipped, and only if no `ticket.repinned` came after it.
  defp skipped_repin(%Ticket{id: id}) do
    skipped =
      Repo.one(
        from e in Forge.Events.Event,
          where:
            e.ticket_id == ^id and e.type == "ticket.branch_updated" and
              not is_nil(fragment("?->'repin'->>'skipped'", e.payload)),
          order_by: [desc: e.seq],
          limit: 1,
          select: %{
            seq: e.seq,
            code: fragment("?->'repin'->>'skipped'", e.payload),
            reason: fragment("?->'repin'->>'reason'", e.payload)
          }
      )

    repinned =
      Repo.one(
        from e in Forge.Events.Event,
          where: e.ticket_id == ^id and e.type == "ticket.repinned",
          select: max(e.seq)
      )

    case skipped do
      %{seq: seq, code: code, reason: reason} when is_nil(repinned) or seq > repinned ->
        %{code: code, reason: reason}

      _none_or_superseded ->
        nil
    end
  end

  @doc """
  The paths among `paths` (under `.forge/`) that are this ticket's to see change: everything but
  **another type's** file. What `drift/2` and `Forge.OwnWorkflow` both ask, so a ticket's own
  change and the default branch's drift are filtered by one rule.
  """
  @spec relevant_paths([String.t()], String.t() | nil) :: [String.t()]
  def relevant_paths(paths, ticket_type),
    do: Enum.reject(paths, &another_type?(&1, TicketTypes.path(ticket_type)))

  # Another type's file changing is not this ticket's drift: a spike's lifecycle is not a bug's.
  # Libraries, prompts and scripts still count whoever uses them — knowing which this type imports
  # means reading it at the pin, and a false "something changed" costs a glance where a missed
  # one costs a ticket failing on a script that was fixed (`docs/design/ticket-types.md`).
  defp another_type?(path, own),
    do: String.starts_with?(path, TicketTypes.dir() <> "/") and path != own

  @doc """
  Adds the steps that admit a ticket to `multi`, under `:number`, `:ticket`, `:admitted`,
  `{:ticket_doc, _}`, `{:first_job, _}` and `:branch`.

  `attrs` may carry `:schedule` — `%{"id", "name", "due_at", "admin"}`, which `Forge.Schedules` passes when a
  schedule admits the ticket — and it is kept in the `ticket.admitted` event. It may carry `:on_hold` (default false, which is the engine's, the fixtures' and the
  release's: they start) and `:milestone_id`. A ticket admitted on hold has run nothing and made
  nothing: no first job and no step conversation, only the entry it waits to make
  (`held_entry`), and its branch, which is cut either way. The ticket goes to the bottom of its
  milestone's order, or of the no-milestone order; the milestone is locked `FOR SHARE` and must
  be open and the project's own, which serialises admission against closing it.

  The caller transacts. `admit/3` is the ordinary caller and does nothing else; a caller with
  more to do in the same transaction adds its own steps around these.
  """
  @spec put_admit(Multi.t(), map(), Project.t(), map(), Events.actor()) :: Multi.t()
  def put_admit(multi, prepared, %Project{} = project, attrs, actor) do
    %{repo: repo, base: base, workflow: workflow, yaml_map: yaml_map} = prepared

    multi
    |> Multi.run(:number, fn repo_, _ ->
      # Serialises admissions per project so two never take the same number. `FOR NO KEY UPDATE`,
      # not `FOR UPDATE`: this transaction goes on to insert dependencies, which take a key-share
      # lock on each dependency's ticket row, while a release holds that row and then writes an
      # event, whose foreign key takes a key-share lock on this one. `FOR UPDATE` conflicts with
      # that lock where `FOR NO KEY UPDATE` does not, so the two cannot wait for each other, and
      # two admissions (and `Dependencies` and `Milestones`, which take the same mode) still do.
      # The mode is an equivalent mutant in the suite, whose sandbox runs a test on one connection.
      repo_.one!(from p in Project, where: p.id == ^project.id, lock: "FOR NO KEY UPDATE")
      {:ok, next_number(repo_, project)}
    end)
    |> Multi.run(:milestone, fn repo_, _ ->
      lock_milestone(repo_, project, attrs[:milestone_id])
    end)
    |> Multi.insert(:ticket, fn %{number: number, milestone: milestone} ->
      Ticket.admit_changeset(
        %Ticket{},
        Map.merge(
          %{
            project_id: project.id,
            number: number,
            title: Map.fetch!(attrs, :title),
            body: Map.get(attrs, :body, ""),
            base_commit: Map.get(prepared, :base_commit, base),
            branch: "ticket/#{number}",
            workflow: yaml_map,
            workflow_commit: base,
            ticket_type: prepared.ticket_type,
            state: workflow.initial,
            workflow_edits: attrs[:workflow_edits] == true
          }
          |> put_priority(Map.get(attrs, :priority)),
          place_attrs(
            project,
            milestone,
            held?(attrs),
            workflow.initial
          )
        )
      )
    end)
    |> Multi.run(:dependencies, fn repo_, %{ticket: ticket} ->
      put_dependencies(repo_, ticket, Map.get(attrs, :depends) || [], held?(attrs))
    end)
    |> Events.log(:admitted, "ticket.admitted", actor, fn %{ticket: ticket} ->
      %{
        ticket_id: ticket.id,
        payload:
          %{
            "number" => ticket.number,
            "state" => workflow.initial,
            "base_commit" => ticket.base_commit,
            "ticket_type" => ticket.ticket_type
          }
          |> put_schedule(attrs[:schedule])
          |> put_outside(attrs, base)
          |> put_admitted_priority(ticket)
      }
    end)
    |> put_admit_dependency_events(actor)
    |> put_admit_switch(attrs, actor)
    |> put_admit_takeover(attrs, actor)
    |> Multi.merge(fn %{ticket: ticket} ->
      body = "# #{ticket.title}\n\n#{ticket.body}"
      name = Workflow.ticket_artifact()

      Artifacts.put_version(Multi.new(), :ticket_doc, ticket.id, name, :document, actor, %{
        content: body,
        parse: false
      })
    end)
    |> Multi.merge(fn %{ticket: ticket} ->
      # A first state that is a chat step opens its conversation instead (its branch is cut below,
      # after the ticket's own exists). On hold, nothing is made: `Forge.Engine.release/2` makes it.
      cond do
        Ticket.held?(ticket) ->
          Multi.new()

        chat_initial?(workflow) ->
          Jobs.put_create_step(Multi.new(), :first_job, ticket, workflow, workflow.initial, nil)

        true ->
          Jobs.put_create(Multi.new(), :first_job, ticket, workflow, workflow.initial)
      end
    end)
    |> Multi.run(:branch, fn _repo, %{ticket: ticket} ->
      case Git.create_branch(repo, ticket.branch, base) do
        :ok -> {:ok, ticket.branch}
        {:error, reason} -> {:error, reason}
      end
    end)
    |> Multi.merge(fn %{ticket: ticket} = changes ->
      if chat_initial?(workflow) and not Ticket.held?(ticket),
        do: Jobs.put_step_branch(Multi.new(), :step_branch, changes.first_job, ticket),
        else: Multi.new()
    end)
  end

  # What a ticket was admitted waiting on is an event each, naming who admitted it, the same one
  # `Dependencies.add/3` writes later (Security 7: every change of what a ticket waits on says by
  # whom), and after `ticket.admitted`, so Activity reads in the order it happened.
  defp put_admit_dependency_events(multi, actor) do
    Multi.run(multi, :dependency_events, fn _repo, %{ticket: ticket, dependencies: targets} ->
      Enum.each(targets, &Forge.Tickets.Dependencies.log_added(ticket, &1, actor))
      {:ok, Enum.map(targets, & &1.number)}
    end)
  end

  # Admitted on hold, outside work included: what a ticket that waits on an open one may still be.
  defp held?(attrs), do: attrs[:on_hold] == true or attrs[:outside_work] == true

  # A priority said at admission is in the event, so Activity shows it came so; normal is what a
  # ticket is without one.
  defp put_admitted_priority(payload, %Ticket{priority: :normal}), do: payload

  defp put_admitted_priority(payload, %Ticket{priority: p}),
    do: Map.put(payload, "priority", Atom.to_string(p))

  defp put_priority(attrs, nil), do: attrs
  defp put_priority(attrs, priority), do: Map.put(attrs, :priority, priority)

  # The tickets the new one is admitted waiting on, by number within the project (another project's
  # number is one that does not exist), and the refusal to start while any is open. Admitting on
  # hold is never refused. The project's row is locked by `:number` above, which is the lock
  # `Dependencies.add/3` holds, so no cycle is possible here either: the new ticket has no
  # dependents yet.
  defp put_dependencies(_repo, _ticket, [], _held), do: {:ok, []}

  defp put_dependencies(repo, %Ticket{} = ticket, numbers, held) do
    numbers = numbers |> Enum.filter(&is_integer/1) |> Enum.uniq()
    in_range = Enum.filter(numbers, &(&1 in 1..ForgeCore.Proposal.max_ticket_number()))

    targets =
      repo.all(
        from t in Ticket,
          where:
            t.project_id == ^ticket.project_id and t.number in ^in_range and
              t.status != :cancelled,
          select: %{id: t.id, number: t.number, title: t.title, status: t.status}
      )

    if length(targets) == length(numbers) do
      waiting =
        for %{status: status, number: number} <- targets, Ticket.open?(status), do: number

      if waiting != [] and not held do
        {:error, {:waits_on, Enum.sort(waiting)}}
      else
        now = DateTime.utc_now(:second)

        repo.insert_all(
          Forge.Tickets.Dependency,
          Enum.map(targets, &%{ticket_id: ticket.id, depends_on_id: &1.id, inserted_at: now})
        )

        {:ok, Enum.sort_by(targets, & &1.number)}
      end
    else
      {:error, :no_such_dependency}
    end
  end

  # A ticket admitted with its switch on records the turn, as turning it on later does
  # (`docs/design/own-workflow.md` § The switch).
  defp put_admit_switch(multi, %{workflow_edits: true} = attrs, actor) do
    Events.log(multi, :switched, "ticket.workflow_edits", actor, fn %{ticket: ticket} ->
      %{
        ticket_id: ticket.id,
        payload: %{"on" => true, "via" => admission_via(attrs[:via], actor)}
      }
    end)
  end

  defp put_admit_switch(multi, _attrs, _actor), do: multi

  # An outside admission says so, and the commit it started from — which is not `base_commit` when
  # the start is not in the default branch's history.
  defp put_outside(payload, %{outside_work: true}, start),
    do: Map.merge(payload, %{"outside" => true, "start_commit" => start})

  defp put_outside(payload, _attrs, _start), do: payload

  # What makes a held ticket a taken-over one: the row naming who, through which door and where
  # the branch will be, then the ticket pointing at it, then the event. Last of the three because
  # the row needs the ticket's id and the ticket the row's. The branch is cut after these, and the
  # take-over's `head` is the commit it will be cut at.
  defp put_admit_takeover(multi, %{outside_work: true} = attrs, actor) do
    multi
    |> Multi.insert(:takeover, fn %{ticket: ticket} ->
      Forge.Tickets.Takeover.take_changeset(
        %Forge.Tickets.Takeover{},
        Map.merge(Forge.Actor.columns(actor), %{
          ticket_id: ticket.id,
          via: admission_via(attrs[:via], actor),
          state: ticket.state,
          head: ticket.workflow_commit,
          taken_at: ticket.held_at
        })
      )
    end)
    |> Multi.update(:taken, fn %{ticket: ticket, takeover: takeover} ->
      Ticket.takeover_changeset(ticket, %{takeover_id: takeover.id})
    end)
    |> Events.log(:taken_over, "ticket.taken_over", actor, fn %{ticket: ticket, takeover: row} ->
      %{
        ticket_id: ticket.id,
        payload: %{
          "state" => ticket.state,
          "via" => row.via,
          "running" => nil,
          "jobs" => [],
          "head" => row.head
        }
      }
    end)
  end

  defp put_admit_takeover(multi, _attrs, _actor), do: multi

  # The door's name; one that says nothing is a page for a person and the API for a token.
  defp admission_via(via, _actor) when via in [:page, :api, :mcp], do: Atom.to_string(via)
  defp admission_via(via, _actor) when via in ["page", "api", "mcp"], do: via
  defp admission_via(_unsaid, {:api, _id, _name}), do: "api"
  defp admission_via(_unsaid, {:user, _id, {:via, _token_id, _name}}), do: "api"
  defp admission_via(_unsaid, {:user, _id, {:via_job, _token_id, _job_id, _words}}), do: "api"
  defp admission_via(_unsaid, _actor), do: "page"

  # A ticket a schedule admitted says which, and the time it was due (`docs/design/schedules.md`).
  defp put_schedule(payload, nil), do: payload
  defp put_schedule(payload, %{} = schedule), do: Map.put(payload, "schedule", schedule)

  # Where a ticket is admitted to — the bottom of its milestone's order or of the unplaced — and the
  # hold it is admitted with, if any.
  defp place_attrs(project, milestone, on_hold, initial) do
    milestone_id = milestone && milestone.id

    Map.merge(
      %{
        milestone_id: milestone_id,
        position: Forge.Milestones.next_position(Repo, project.id, milestone_id)
      },
      held_attrs(on_hold, initial)
    )
  end

  # The hold a ticket is admitted with: what it waits to make is its first state, entered as a
  # first state is — no arrival, no session to fork.
  defp held_attrs(false, _initial), do: %{}

  defp held_attrs(true, initial) do
    %{
      held_at: DateTime.utc_now(:second),
      held_entry: %{"state" => initial, "entered" => nil, "came_back" => false}
    }
  end

  # The milestone a ticket is admitted into, locked `FOR SHARE`: open, and of this project. Nil is
  # no milestone. `{:error, :milestone}` is one of another project, a closed one or one that does
  # not exist — all one answer, so a milestone of another project is not told apart from none.
  defp lock_milestone(_repo, _project, nil), do: {:ok, nil}

  defp lock_milestone(repo, %Project{id: project_id}, id) do
    case Forge.Milestones.lock_open(repo, project_id, id, :share) do
      %Forge.Milestones.Milestone{} = milestone -> {:ok, milestone}
      nil -> {:error, :milestone}
    end
  end

  defp chat_initial?(workflow),
    do: ForgeCore.Workflow.State.chat?(Workflow.state(workflow, workflow.initial))

  # What the validator asks of the repository, answered at the commit the workflow is read at:
  # a prompt file under `.forge/`, a command's script by its full path, and a library's text.
  defp at_commit(reader, base) do
    [
      prompt_exists: &Reader.exists?(reader, base, ".forge/" <> &1),
      file_exists: &Reader.exists?(reader, base, &1),
      read_library: &Reader.read(reader, base, ".forge/" <> &1)
    ]
  end

  defp workflow_yaml(reader, base, path) do
    case Reader.read(reader, base, path) do
      {:ok, yaml} -> {:ok, yaml}
      :error -> {:error, {:no_workflow_file, path}}
    end
  end

  defp next_number(repo, %Project{id: project_id}) do
    (repo.one(from t in Ticket, where: t.project_id == ^project_id, select: max(t.number)) || 0) +
      1
  end

  @doc """
  The pinned workflow of a ticket, as a struct. Raises if the pin can no longer be built — which
  is a grammar change, not a validator rule (`parsed_workflow/1`).
  """
  @spec workflow(Ticket.t()) :: Workflow.t()
  def workflow(%Ticket{} = ticket) do
    {:ok, workflow} = parsed_workflow(ticket)
    workflow
  end

  @doc """
  The pinned workflow, or the errors that stopped it being built.

  A definition is validated when the ticket is admitted and pinned as it was then, and **a pinning
  is read as it was admitted** (`docs/design/workflow-grammar-v1.md` § Pinning): it is built
  against the grammar and not validated again, so a rule added to the validator binds the next
  admission and never a stored pin. 0.16.0 validated on every read and its `commit-message` rule
  gave a 500 on every ticket admitted before it. What can still fail is a pin the grammar can no
  longer build, a key it dropped, long after it was written. Callers serving more than one ticket
  at a time use this, so that one such row cannot take the others down with it.
  """
  @spec parsed_workflow(Ticket.t()) :: {:ok, Workflow.t()} | {:error, [ForgeCore.Error.t()]}
  def parsed_workflow(%Ticket{workflow: map, workflow_from: :branch}) do
    # **The merge guard is a read rule, not a stored one** (`docs/design/own-workflow.md` § The merge
    # guard): a pin read from the ticket's own branch is read with every edge into a merging state
    # approving the changeset, so it ends exactly when a pin from the default branch replaces it,
    # and every path that reads the workflow — the engine, a person's act, the queue — agrees.
    with {:ok, workflow} <- Parser.from_pinned(map),
         do: {:ok, Workflow.with_merge_approval(workflow)}
  end

  def parsed_workflow(%Ticket{workflow: map}), do: Parser.from_pinned(map)

  @spec get!(String.t()) :: Ticket.t()
  def get!(id), do: Repo.get!(Ticket, id)

  @doc """
  Looks a ticket up by project name and number given as strings, as URLs and refs carry
  them. `{:ok, ticket, project}` or `:error` for anything that is not a ticket.
  """
  @spec fetch(String.t(), String.t()) :: {:ok, Ticket.t(), Project.t()} | :error
  def fetch(project_name, number) when is_binary(project_name) and is_binary(number) do
    with %Project{} = project <- Projects.by_name(project_name),
         {n, ""} when n > 0 and n <= @max_number <- Integer.parse(number),
         %Ticket{} = ticket <- Repo.get_by(Ticket, project_id: project.id, number: n) do
      {:ok, ticket, project}
    else
      _ -> :error
    end
  end

  @doc "Like `fetch/2` but raises `Ecto.NoResultsError`, which the web layer renders as 404."
  @spec fetch!(String.t(), String.t()) :: {Ticket.t(), Project.t()}
  def fetch!(project_name, number) do
    case fetch(project_name, number) do
      {:ok, ticket, project} -> {ticket, project}
      :error -> raise Ecto.NoResultsError, queryable: Ticket
    end
  end

  @doc "The highest number a ticket of `project` has, or nil before its first."
  @spec last_number(Project.t()) :: pos_integer() | nil
  def last_number(%Project{id: project_id}),
    do: Repo.one(from t in Ticket, where: t.project_id == ^project_id, select: max(t.number))

  @doc """
  The ticket of `project` that has `number`, or nil. **A number no ticket can have is nobody's, not
  a crash**: the column is a 32-bit integer and a query for a larger one raises
  `DBConnection.EncodeError` before it reaches the table, so a number off the wire (an API body, an
  MCP argument) is asked here and not of `Repo.get_by/2`.
  """
  @spec get_by_number(Project.t(), term()) :: Ticket.t() | nil
  def get_by_number(%Project{id: project_id}, number)
      when is_integer(number) and number > 0 and number <= @max_number,
      do: Repo.get_by(Ticket, project_id: project_id, number: number)

  def get_by_number(%Project{}, _number), do: nil

  @spec get_by_number!(Project.t(), pos_integer()) :: Ticket.t()
  def get_by_number!(%Project{id: project_id}, number) do
    Repo.one!(from t in Ticket, where: t.project_id == ^project_id and t.number == ^number)
  end

  @doc """
  The tickets of a project, or of every project, **leaving out cancelled ones**: a cancelled ticket
  is hidden everywhere a ticket is listed, and reached only by its own address
  (`docs/design/workflow-grammar-v1.md` § Cancelling a ticket).
  """
  @spec list(Project.t() | nil) :: [Ticket.t()]
  def list(project \\ nil)

  def list(nil),
    do: Repo.all(from t in visible(Ticket), order_by: [asc: t.inserted_at])

  def list(%Project{} = project), do: list(project, [])

  @doc """
  A project's listed tickets narrowed by `filters`, which combine: `:state` (a state name) and
  `:open` (true: status active or stuck). A state no ticket is in is an empty list, not an error.
  Cancelled tickets stay out, as in `list/1`, which a filter cannot bring back.
  """
  @spec list(Project.t(), keyword()) :: [Ticket.t()]
  def list(%Project{id: id}, filters) do
    query = from t in visible(Ticket), where: t.project_id == ^id, order_by: [asc: t.number]

    query =
      Enum.reduce(filters, query, fn
        {:state, state}, query when is_binary(state) ->
          from t in query, where: t.state == ^state

        {:open, true}, query ->
          from t in query, where: t.status in ^Ticket.open_statuses()

        _other, query ->
          query
      end)

    Repo.all(query)
  end

  @doc """
  Every ticket of a project, cancelled ones included: for what a cancel must not change — money
  already spent, and which ticket a proposal came from. Anything that *lists* tickets uses
  `list/1`.
  """
  @spec all(Project.t()) :: [Ticket.t()]
  def all(%Project{id: id}),
    do: Repo.all(from t in Ticket, where: t.project_id == ^id, order_by: [asc: t.number])

  @doc "Narrows a ticket query to the tickets that are listed: every one but a cancelled one."
  @spec visible(Ecto.Queryable.t()) :: Ecto.Query.t()
  def visible(query), do: from(t in query, where: t.status != :cancelled)

  @doc "The project a ticket belongs to, by id, or nil — one indexed read, for filtering events."
  @spec project_id(String.t() | nil) :: String.t() | nil
  def project_id(nil), do: nil

  def project_id(ticket_id),
    do: Repo.one(from t in Ticket, where: t.id == ^ticket_id, select: t.project_id)

  @spec project_of(Ticket.t()) :: Project.t()
  def project_of(%Ticket{project_id: id}), do: Projects.get!(id)

  @doc """
  Whether anything has ever run for the ticket, or it was ever taken over: a workflow job or a command handed to a machine
  (`started_at` is set), or a chat step's conversation opened (it has a `state`). A derived read
  and not a column, so there is no second source of truth to keep in step.

  `mark_started` writes `started_at` before it pushes to the worker, so a job whose push failed
  counts as started, and the ticket is released without a refresh: some machine may hold a worktree
  of the old pin. That is the safe side of the question.
  """
  @spec started?(Ticket.t()) :: boolean()
  def started?(%Ticket{id: id}), do: id in started_ids([id])

  @doc "`started?/1` for many tickets at once: the ids among `ticket_ids` that have started."
  @spec started_ids([String.t()]) :: [String.t()]
  def started_ids([]), do: []

  def started_ids(ticket_ids) do
    Repo.all(
      from s in subquery(started_query()),
        where: s.ticket_id in ^ticket_ids,
        distinct: true,
        select: s.ticket_id
    )
  end

  # Every ticket that has started (`started?/1`), as a query of `%{ticket_id: id}`: the one
  # definition `started_ids/1` asks, filtered to the tickets it is given.
  defp started_query do
    ran =
      from j in Job,
        where: not is_nil(j.ticket_id),
        where:
          (j.kind in [:workflow, :command] and not is_nil(j.started_at)) or
            (j.kind == :chat and not is_nil(j.state)),
        select: %{ticket_id: j.ticket_id}

    # **A take-over is a start**: work was begun outside, so a release must not re-pin the ticket
    # at the default branch's head and move its branch (`docs/design/outside-work.md`).
    taken = from k in Forge.Tickets.Takeover, select: %{ticket_id: k.ticket_id}

    # **A chat's merge into the ticket is a start too**: the branch holds work a release must not move
    # it from under (`docs/design/own-workflow.md` § A chat merges into the ticket).
    merged =
      from e in Forge.Events.Event,
        where: e.type == "chat.merged_into_ticket" and not is_nil(e.ticket_id),
        select: %{ticket_id: e.ticket_id}

    ran |> union_all(^taken) |> union_all(^merged)
  end

  @doc """
  Changes a ticket's title, in any status. The title is trimmed and may not be blank. **A release
  ticket's is refused** with `:release_title`: it is its version, set by the release itself
  (`Forge.ReleaseTickets`), and the next release reads it to find what shipped since. Writes no new
  version of the `ticket` document, and an event with the old and the new title.
  """
  @spec retitle(Ticket.t(), String.t(), Events.actor()) ::
          {:ok, Ticket.t()} | {:error, :release_title | :blank | Ecto.Changeset.t()}
  def retitle(%Ticket{id: id}, title, actor) when is_binary(title) do
    title = String.trim(title)

    Multi.new()
    |> Multi.run(:locked, fn repo, _ ->
      ticket = repo.one!(from t in Ticket, where: t.id == ^id, lock: "FOR UPDATE")

      cond do
        Forge.ReleaseTickets.release?(ticket) -> {:error, :release_title}
        title == "" -> {:error, :blank}
        true -> {:ok, ticket}
      end
    end)
    |> Multi.update(:ticket, fn %{locked: locked} ->
      Ticket.rename_changeset(locked, %{title: title})
    end)
    |> Events.log(:retitled, "ticket.retitled", actor, fn %{locked: locked} ->
      %{ticket_id: id, payload: %{"from" => locked.title, "to" => title}}
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{ticket: ticket}} ->
        Events.notify(id)
        {:ok, ticket}

      {:error, :locked, reason, _changes} ->
        {:error, reason}

      {:error, :ticket, changeset, _changes} ->
        {:error, changeset}
    end
  end

  @doc """
  Turns a ticket's switch for changing its own workflow on or off
  (`docs/design/own-workflow.md` § The switch). The row is locked and re-read; a ticket that is done
  or cancelled refuses (`{:error, {:not_open, status}}`), and turning it to what it already is writes
  nothing. Each turn is `ticket.workflow_edits` `{on, via}` with `actor`, `via` being the door it came
  through (`"page"` or `"api"`). **Whether `actor` may is the caller's** (`Forge.Operator`): this is
  the write and not the guard, and no job's token reaches it.
  """
  @spec set_workflow_edits(Ticket.t(), boolean(), Events.actor(), String.t()) ::
          {:ok, Ticket.t()} | {:error, term()}
  def set_workflow_edits(%Ticket{id: id}, on?, actor, via) when is_boolean(on?) do
    Multi.new()
    |> Multi.run(:locked, fn repo, _changes ->
      case repo.one!(from t in Ticket, where: t.id == ^id, lock: "FOR UPDATE") do
        %Ticket{status: status} = locked when status in [:active, :stuck] -> {:ok, locked}
        %Ticket{status: status} -> {:error, {:not_open, status}}
      end
    end)
    |> Multi.merge(fn
      %{locked: %Ticket{workflow_edits: ^on?}} ->
        Multi.new()

      %{locked: locked} ->
        Multi.new()
        |> Multi.update(:ticket, Ticket.workflow_edits_changeset(locked, %{workflow_edits: on?}))
        |> Events.log(:switched, "ticket.workflow_edits", actor, %{
          ticket_id: id,
          payload: %{"on" => on?, "via" => via}
        })
    end)
    |> Repo.transaction()
    |> case do
      {:ok, changes} ->
        ticket = changes[:ticket] || changes.locked
        Events.notify(id)
        {:ok, ticket}

      {:error, :locked, reason, _changes} ->
        {:error, reason}

      {:error, step, reason, _changes} ->
        {:error, {step, reason}}
    end
  end

  @doc "Adds a ticket update to a multi."
  @spec put_progress(Multi.t(), term(), Ticket.t(), map()) :: Multi.t()
  def put_progress(multi, key, %Ticket{} = ticket, attrs) do
    Multi.update(multi, key, Ticket.progress_changeset(ticket, attrs))
  end

  @doc """
  Which time `ticket` is in its current state: the transitions that brought it there, or 1 for a
  ticket that has not left the state it was admitted into. A queue item's context draws it as
  *review · visit 2* (`docs/design/ui.md` § The queue).
  """
  @spec visit(Ticket.t()) :: pos_integer()
  def visit(%Ticket{id: id, state: state}) do
    Repo.one(
      from e in Forge.Events.Event,
        where: e.ticket_id == ^id and e.type == "transition.taken",
        where: fragment("?->>'to'", e.payload) == ^state,
        select: count()
    )
    |> max(1)
  end
end
