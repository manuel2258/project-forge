defmodule ForgeWeb.Components.TakeoverBand do
  @moduledoc """
  What a **taken-over** ticket draws where a hold's band is (`docs/design/ui.md` § The ticket,
  `docs/design/outside-work.md`): who took it over and how long ago, the commits pushed to its
  branch since — *recorded when it is handed back* — **Copy fetch**, the line that fetches the
  branch, and **Stop now** while a run of its state is going: one line (`ForgeWeb.UI.Feedback.band/1`).
  Neutral, as a hold's band is: nothing waits on you. **Handing it back is not here**: it is the
  foot bar's way forward and its sheet, which holds the step picker and the note.

  **Nothing here carries a token.** The fetch line is the project's git address and the branch,
  and a person's own token is the credential they already hold. A hand-back's note is drawn as
  text and never as markup; its limit is `Forge.Tickets.Takeover.note_limit/0`, enforced by
  `Forge.Operator` and never by cutting what was typed.

  The two reads (`facts/2`, `steps/2`) are made on a load, never in a render.
  """

  use ForgeWeb, :html

  import ForgeWeb.Operator.Components, only: [copyable: 1]

  alias Forge.{Engine, Git, Jobs, Projects, Repo}
  alias Forge.Tickets.{Takeover, Ticket}
  alias ForgeCore.Workflow
  alias ForgeWeb.Format
  alias ForgeWeb.Operator.Actions

  @doc """
  The open take-over of the ticket as the band draws it, or nil for a ticket that is not taken
  over: `by` (an event's actor map, nil when the person or token is gone), `at`, `via`, `state`,
  `pushed` (how many commits were pushed to the branch since — the ones a hand-back would record,
  as `Forge.Engine.hand_back/3` counts them) and `fetch`, the line to copy.
  """
  @spec facts(Ticket.t(), Forge.Projects.Project.t()) :: map() | nil
  def facts(%Ticket{takeover_id: nil}, _project), do: nil

  def facts(%Ticket{takeover_id: id} = ticket, project) do
    case Repo.get(Takeover, id) do
      nil ->
        nil

      takeover ->
        takeover = Repo.preload(takeover, [:token, :via_token])
        who = Takeover.taker(takeover)

        %{
          by: who && Forge.Events.encode_actor(who),
          at: takeover.taken_at,
          via: takeover.via,
          state: takeover.state,
          pushed: pushed(ticket, project, takeover),
          fetch: fetch_line(project, ticket)
        }
    end
  end

  # `git fetch <address> ticket/<n>`: the address is the project's and never carries a credential.
  defp fetch_line(project, ticket), do: "git fetch #{Git.Url.for(project)} #{ticket.branch}"

  defp pushed(ticket, project, takeover) do
    repo = Projects.repo_path(project)

    case Git.resolve(repo, "refs/heads/" <> ticket.branch) do
      {:ok, head} ->
        pushed = Engine.pushed_commits(repo, takeover, Engine.jobs_changeset(ticket), head)
        length(pushed["list"]) + pushed["more"]

      _unreadable ->
        0
    end
  end

  @doc """
  Every state of the ticket's pinned workflow a hand-back may continue from, in the workflow's own
  order: `name`, `kind` — `:here` for the state it rests in (a release, or a run again of a stuck
  one), `:edge` for a state a declared transition from it reaches, `:jump` for any other — and
  `missing`, the documents the run a hand-back there starts would read and has no version of — the
  state's own job and every later one up to where a person decides — which refuse the hand-back
  (`Forge.Jobs.missing_inputs/3`: the names of what `Forge.Jobs.missing_needs/3` finds, which is what
  the refusal lists). The `:here` row of a ticket that
  is stuck and can be run again lists them too, as that hand-back runs the state again; a held
  ticket that is only released continues what it was doing and misses nothing.
  """
  @spec steps(Ticket.t(), Workflow.t()) :: [map()]
  def steps(%Ticket{} = ticket, %Workflow{} = workflow) do
    jumps = MapSet.new(Engine.jumps(ticket, workflow))

    for name <- Workflow.state_names(workflow) do
      cond do
        name == ticket.state ->
          %{name: name, kind: :here, missing: missing_here(ticket, workflow)}

        MapSet.member?(jumps, name) ->
          %{name: name, kind: :jump, missing: Jobs.missing_inputs(ticket, workflow, name)}

        true ->
          %{name: name, kind: :edge, missing: Jobs.missing_inputs(ticket, workflow, name)}
      end
    end
  end

  defp missing_here(%Ticket{status: :stuck} = ticket, workflow) do
    if Engine.retryable?(ticket),
      do: Jobs.missing_inputs(ticket, workflow, ticket.state),
      else: []
  end

  defp missing_here(_ticket, _workflow), do: []

  @doc """
  Who took it over, as the page says it: the viewer as *you*, a token as `API · <name>`, a person through a token with *· via token <name>*, another
  member by the address Activity shows (`addresses`, `Forge.Accounts.addresses/1`), else *a member*.
  """
  @spec who(map() | nil, String.t(), %{String.t() => String.t()}) :: String.t()
  def who(%{"kind" => "user", "id" => me} = actor, me, _addresses),
    do: Format.with_via("you", actor)

  def who(%{"kind" => "user", "id" => id} = actor, _me, addresses),
    do: Format.with_via(Map.get(addresses, id, "a member"), actor)

  def who(%{"kind" => "api"} = actor, _me, _addresses), do: Format.author(actor) || "a token"
  def who(_gone, _me, _addresses), do: "someone"

  @doc """
  The band of a taken-over ticket (`docs/design/ui.md` § The ticket): one line — *Taken over by …
  · ago* in bold, what was pushed since after it, and at the right *Copy fetch* (the line that
  fetches the branch, which is the project's address and carries no credential) and *Stop now*
  while a run of its state is going. **Hand back is not here**: it is the foot bar's way forward
  and its sheet (`ForgeWeb.WayForward`), one control for one act (`docs/design/outside-work.md`
  § Handing it back).
  """
  attr :ticket, :map, required: true
  attr :takeover, :map, required: true
  attr :stoppable, :boolean, required: true
  attr :refusal, :map, default: nil
  attr :me, :string, required: true
  attr :addresses, :map, required: true
  attr :now, :any, required: true

  def band(assigns) do
    ~H"""
    <ForgeWeb.UI.Feedback.band
      id="hold-band"
      class="ticket-hold ticket-takeover"
      title_id="takeover-word"
      title={"Taken over by #{who(@takeover.by, @me, @addresses)} · #{Format.ago_phrase(@takeover.at, @now)}"}
    >
      <:facts>
        <span id="takeover-pushed" class="ui-band-fact">{pushed_words(@takeover.pushed)}</span>
      </:facts>
      <:actions>
        <%!-- The fetch line rides on the button, in `data-copy` and `title`: the copy hook takes it
              from there, so nothing of it is drawn on the band. --%>
        <button
          id="takeover-fetch-copy"
          type="button"
          phx-hook="ForgeWeb.Operator.Components.CopyToClipboard"
          data-copy={@takeover.fetch}
          title={@takeover.fetch}
          class="ui-btn ui-btn--outline ui-btn--md"
        >
          <span data-label>Copy fetch</span>
        </button>
        <.confirm
          :if={@stoppable}
          id="stop-now"
          label="Stop now"
          act="Stop it"
          sentence="Stop the run now? What it spent is counted, and the state runs again when you hand it back."
          tone="neutral"
          size="md"
          phx-click="stop-now"
          phx-value-ticket={@ticket.id}
        />
      </:actions>
      <Actions.refused id="hold-refusal" refusal={@refusal} at={~w(stop-now)} />
    </ForgeWeb.UI.Feedback.band>
    """
  end

  @doc """
  The read the stuck item of a **moved branch** is drawn from (`docs/design/outside-work.md` §
  Keeping the job's work), or nil: the stop's facts as `Forge.Engine.branch_moved_stop/1` has them
  and `fetch`, the line that fetches the job's kept work. Made on a load, never in a render.
  """
  @spec moved(Ticket.t(), Forge.Projects.Project.t()) :: map() | nil
  def moved(%Ticket{} = ticket, project) do
    case Engine.branch_moved_stop(ticket) do
      nil ->
        nil

      stop ->
        pushers = stop["pushers"] || []

        %{
          job_id: stop["job_id"],
          kept?: is_binary(stop["kept"]),
          arrived: stop["arrived"] || [],
          pushers: pushers,
          addresses:
            Forge.Accounts.addresses(for(%{"kind" => "user", "id" => id} <- pushers, do: id)),
          fetch: "git fetch #{Git.Url.for(project)} refs/forge/kept/#{stop["job_id"]}"
        }
    end
  end

  @doc """
  What a ticket stopped because its branch moved during a job says: the commits that arrived and who
  pushed them and where the job's work is kept (a line to copy). **It has no button**: the three ways
  out — *Keep the job's work*, *Take it over*, *Run again* — are rows of the way forward's sheet
  (`ForgeWeb.WayForward`), the one control, and a refusal of keeping (the two clash in some paths,
  say) is drawn by it and leaves all three.
  """
  attr :moved, :map, required: true
  attr :me, :string, required: true
  attr :addresses, :map, required: true

  def moved_branch(assigns) do
    ~H"""
    <div id="moved-branch" class="ticket-moved">
      <p id="moved-arrived" class="text-sm/[1.55]">
        {arrived_words(length(@moved.arrived))}
        <span :if={@moved.pushers != []}>
          Pushed by {Enum.map_join(
            @moved.pushers,
            ", ",
            &who(&1, @me, Map.merge(@addresses, @moved.addresses))
          )}.
        </span>
      </p>
      <ul :if={@moved.arrived != []} id="moved-commits" class="ticket-moved-commits">
        <li :for={commit <- @moved.arrived} class="ticket-moved-commit">
          <span class="font-mono text-ink-3">{String.slice(commit["sha"], 0, 8)}</span>
          <span class="min-w-0 [overflow-wrap:anywhere]">{commit["subject"]}</span>
        </li>
      </ul>
      <div :if={@moved.kept?} id="moved-kept" class="flex flex-col gap-2">
        <p class="text-sm/[1.55] text-ink-2">
          The job's work is kept aside, not on the branch. Fetch it to look:
        </p>
        <.copyable id="moved-fetch" value={@moved.fetch} />
      </div>
      <p :if={!@moved.kept?} id="moved-nothing-kept" class="text-sm/[1.55] text-ink-2">
        The worker could not keep the job's work, so only Run again and Take over remain.
      </p>
      <p class="text-[12.5px] text-ink-2">
        Keeping the job's work, taking it over and running the step again on the new commits are
        in the ways forward below: one control, at the foot.
      </p>
    </div>
    """
  end

  defp arrived_words(0), do: "The branch moved while the job ran."
  defp arrived_words(1), do: "1 commit arrived on the branch while the job ran."
  defp arrived_words(n), do: "#{n} commits arrived on the branch while the job ran."

  @doc "What a hand-back step is, in the words the way-forward sheet says it in."
  @spec kind_word(:here | :edge | :jump) :: String.t()
  def kind_word(:here), do: "where it rests"
  def kind_word(:edge), do: "transition"
  def kind_word(:jump), do: "jump"

  defp pushed_words(0), do: "nothing pushed to the branch since"

  defp pushed_words(1),
    do: "1 commit pushed to the branch since; recorded when it is handed back"

  defp pushed_words(n),
    do: "#{n} commits pushed to the branch since; recorded when it is handed back"

  @doc """
  What the details draw beside *Put on hold*: **Take over**. With a run going it asks what to do
  with it, *Stop it now* or *Let it finish*, neither preselected — the page presses nothing for the
  person (`docs/design/outside-work.md`).
  """
  attr :ticket, :map, required: true
  attr :running, :boolean, required: true
  attr :refusal, :map, default: nil

  def take_over(assigns) do
    ~H"""
    <div
      :if={@ticket.status in Forge.Tickets.Ticket.open_statuses() and @ticket.takeover_id == nil}
      id="take-over"
      class="flex flex-col gap-2"
    >
      <.button
        :if={not @running}
        id="take-over-ticket"
        type="button"
        variant="outline"
        size="lg"
        phx-click="take-over"
        phx-value-ticket={@ticket.id}
      >
        Take over
      </.button>
      <div :if={@running} id="take-over-choice" class="flex flex-col gap-2">
        <p class="text-[12.5px] text-ink-2">
          A run of {@ticket.state} is going. Take over by stopping it now, or let it finish first.
        </p>
        <.button
          id="take-over-stop"
          type="button"
          variant="outline"
          size="lg"
          phx-click="take-over"
          phx-value-ticket={@ticket.id}
          phx-value-running="stop"
        >
          Take over, stop it now
        </.button>
        <.button
          id="take-over-finish"
          type="button"
          variant="outline"
          size="lg"
          phx-click="take-over"
          phx-value-ticket={@ticket.id}
          phx-value-running="finish"
        >
          Take over, let it finish
        </.button>
      </div>
      <Actions.refused id="take-over-refusal" refusal={@refusal} at={~w(take-over)} />
    </div>
    """
  end
end
