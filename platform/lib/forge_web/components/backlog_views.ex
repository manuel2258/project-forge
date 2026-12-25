defmodule ForgeWeb.BacklogViews do
  @moduledoc """
  The backlog and a milestone's page (`docs/design/ui.md` § The backlog page, § A milestone's page):
  every open ticket of a project in the order it will be started, by milestone and by priority.
  It replaces the project page's Milestones view; `ForgeWeb.BacklogLive` draws `backlog/1` and
  `ForgeWeb.MilestoneLive` draws `milestone/1`.

  A milestone is a card: its name (a link to its own page), a progress bar and its figure, and its
  open tickets in **High, Normal and Low groups**, each in its own order — a ticket in a higher
  group is started before any in a lower one, whatever its place. A group is its own list to drag
  in; a ticket's priority is changed from its menu and sends it to the bottom of its new group.

  **One row, three ways to order it.** Every ticket row has a drag handle and, in its **⋯** menu,
  move buttons (to the top, up one, down one), a *Move to* select for its milestone, its priority
  and what it waits on; a phone can do all of it, and each does the same thing — one
  `Forge.Operator` call — so a drag is never the only way. The drag is a colocated hook on pointer
  events (HTML5 drag and drop is poor on touch), pushes one event on pointer-up and nothing before
  it, and **cancels and restores the order when the connection drops**, so a drag cut off by a
  reconnect moves nothing (`docs/design/ui.md` § A reconnect is not a reload).

  A ticket on hold shows *on hold* and **Release**, a refusal of which is said on its own row; a
  ticket that has never started and waits on an open ticket shows Release disabled, with the reason
  beside it. One that is taken over shows *taken over* and **Hand back**. A ticket that waits on one
  placed below it is **marked**, never moved. None of it is drawn in the colour that means waiting
  on you, because nothing is.

  Text a person wrote — a name, a description, a title — is drawn as text and wrapped, never as
  markup and never wider than its column.
  """

  use ForgeWeb, :html

  alias Forge.Milestones.Milestone
  alias ForgeWeb.Components.DependsOn
  alias ForgeWeb.Format
  alias ForgeWeb.Operator.{Actions, Drafts}

  @doc "The words of a priority group's heading."
  @spec priority_label(atom()) :: String.t()
  def priority_label(:high), do: "High"
  def priority_label(:normal), do: "Normal"
  def priority_label(:low), do: "Low"

  @doc "The backlog page's body. `overview` is `Forge.Milestones.overview/1`."
  attr :overview, :map, required: true
  attr :project, :any, required: true
  attr :drafts, :map, required: true
  attr :refusal, :map, default: nil
  attr :menu, :string, default: nil

  attr :options, :list,
    required: true,
    doc: "`Forge.Tickets.Dependencies.options/2` of the project"

  def backlog(assigns) do
    assigns =
      assign(assigns,
        open: Enum.map(assigns.overview.milestones, & &1.milestone),
        count: length(assigns.overview.milestones)
      )

    ~H"""
    <section id="project-backlog" class="backlog">
      <Actions.refused id="milestones-refusal" refusal={@refusal} at={["milestones"]} />

      <form
        id="milestone-create"
        phx-change="draft:change"
        phx-submit="milestones:create"
        class="ms-create"
      >
        <input type="hidden" name="draft" value="milestone-create" />
        <label class="ms-field">
          <span class="ui-field-label">New milestone</span>
          <input
            type="text"
            name="name"
            class="ui-field-input"
            autocomplete="off"
            maxlength={Milestone.name_limit() * 2}
            placeholder="Name it after the goal"
            value={Drafts.field(@drafts, "milestone-create", "name")}
          />
        </label>
        <.button type="submit" variant="outline" size="md">Create</.button>
      </form>

      <p :if={@count == 0} id="milestones-none" class="project-empty">
        A milestone is a named goal — what the next few tickets are for. Create one above, put
        tickets in it, order them, and release the top one when it is its turn.
        <span :if={@overview.closed != []}>
          Every milestone here is closed: reopen one below, or create a new one.
        </span>
      </p>
      <p
        :if={@count > 0 and @overview.current == nil}
        id="milestones-no-current"
        class="project-empty"
      >
        No milestone is marked current. Mark one with <em>Make current</em> and it comes first.
      </p>

      <div
        id="ms-list"
        class="ms-list"
        phx-hook=".SortableRows"
        data-key="milestone"
        data-event="milestones:drag_milestone"
      >
        <.card
          :for={entry <- ordered(@overview)}
          pinned={entry.milestone.current}
          first={first_open?(@overview, entry)}
          last={last_open?(@overview, entry)}
          entry={entry}
          overview={@overview}
          options={@options}
          open={@open}
          drafts={@drafts}
          refusal={@refusal}
          menu={@menu}
          project={@project}
        />
      </div>

      <div id="ms-unplaced" class="ms-card">
        <div class="ms-head">
          <.eyebrow>No milestone · {length(@overview.unplaced)}</.eyebrow>
        </div>
        <.groups
          id="ms-rows-none"
          list="none"
          groups={@overview.unplaced_groups}
          overview={@overview}
          options={@options}
          open={@open}
          refusal={@refusal}
          menu={@menu}
          project={@project}
          empty="No tickets are waiting outside a milestone."
        />
      </div>

      <details :if={@overview.closed != []} id="ms-closed" class="ms-closed">
        <summary class="ticket-history-summary">
          <span class="ticket-history-mark" aria-hidden="true">▸</span>
          <.eyebrow>Closed · {length(@overview.closed)}</.eyebrow>
        </summary>
        <div
          :for={entry <- @overview.closed}
          id={"ms-closed-#{entry.milestone.id}"}
          class="ms-closed-row"
        >
          <.link
            navigate={~p"/projects/#{@project.name}/milestones/#{entry.milestone.id}"}
            class="ms-name"
          >
            {entry.milestone.name}
          </.link>
          <span class="ms-progress">{progress(entry.progress)}</span>
          <.button
            type="button"
            variant="outline"
            size="sm"
            phx-click="milestones:reopen"
            phx-value-id={entry.milestone.id}
          >
            Reopen
          </.button>
        </div>
      </details>

      <.sortable_hook />
    </section>
    """
  end

  @doc "A milestone's own page body. `page` is `Forge.Milestones.page/2`."
  attr :page, :map, required: true
  attr :project, :any, required: true
  attr :drafts, :map, required: true
  attr :refusal, :map, default: nil
  attr :menu, :string, default: nil
  attr :options, :list, required: true

  def milestone(assigns) do
    entry = assigns.page.entry
    open = Enum.map(assigns.page.milestones, & &1.milestone)
    assigns = assign(assigns, entry: entry, m: entry.milestone, open: open)

    ~H"""
    <section id="milestone-page" class="backlog">
      <Actions.refused id="milestones-refusal" refusal={@refusal} at={["milestones"]} />
      <.card
        entry={@entry}
        overview={@page}
        options={@options}
        open={@open}
        drafts={@drafts}
        refusal={@refusal}
        menu={@menu}
        project={@project}
        pinned={true}
        first={true}
        last={true}
        full={true}
      />
      <.sortable_hook />
    </section>
    """
  end

  defp sortable_hook(assigns) do
    ~H"""
    <script :type={Phoenix.LiveView.ColocatedHook} name=".SortableRows">
      // Dragging a row by its handle. Pointer events, not HTML5 drag and drop, which is poor on
      // touch. The DOM is reordered under the finger and **one** event is pushed on pointer-up:
      // the id of the row and of the row it now sits before (nothing: the bottom). A drag the
      // connection outlives is not a drag the server hears of — when the socket drops, the order
      // is put back and nothing is sent (`docs/design/ui.md` § A reconnect is not a reload).
      export default {
        mounted() {
          this.drag = null
          this.onDown = (event) => {
            const handle = event.target.closest("[data-handle]")
            if (!handle || !this.el.contains(handle) || (event.button ?? 0) !== 0) return
            const row = handle.closest("[data-id]")
            // Only this list's own rows: a ticket's handle sits inside a milestone's card, in a
            // list of its own, and bubbles up to this one.
            if (!row || row.parentElement !== this.el) return
            event.preventDefault()
            handle.setPointerCapture?.(event.pointerId)
            this.drag = {row, handle, pointer: event.pointerId, order: this.order()}
            row.classList.add("ms-row--dragging")
          }
          this.onMove = (event) => {
            if (!this.drag || event.pointerId !== this.drag.pointer) return
            const over = document.elementFromPoint(event.clientX, event.clientY)
            // The child of this list the pointer is over, or inside: a milestone's card is dragged
            // over another card's ticket rows, which are rows of a list of their own.
            let other = over
            while (other && other.parentElement !== this.el) other = other.parentElement
            if (!other || other === this.drag.row) return
            const box = other.getBoundingClientRect()
            const after = event.clientY > box.top + box.height / 2
            this.el.insertBefore(this.drag.row, after ? other.nextSibling : other)
          }
          this.onUp = (event) => {
            if (!this.drag || event.pointerId !== this.drag.pointer) return
            const {row, order} = this.drag
            this.finish()
            const now = this.order()
            if (now.join() === order.join()) return
            const next = row.nextElementSibling
            const payload = {before: next ? next.dataset.id : null}
            payload[this.el.dataset.key] = row.dataset.id
            // The server answers whether the order stands: where it refused, or kept the old one,
            // the order drawn under the finger is put back.
            this.pushEvent(this.el.dataset.event, payload, (reply) => {
              if (reply && reply.restore) this.restore(order)
            })
          }
          this.onCancel = () => this.cancel()
          this.el.addEventListener("pointerdown", this.onDown)
          this.el.addEventListener("pointermove", this.onMove)
          this.el.addEventListener("pointerup", this.onUp)
          this.el.addEventListener("pointercancel", this.onCancel)
        },
        disconnected() { this.cancel() },
        destroyed() { this.cancel() },
        order() { return Array.from(this.el.children).map((li) => li.dataset.id) },
        finish() {
          if (!this.drag) return
          this.drag.row.classList.remove("ms-row--dragging")
          this.drag.handle.releasePointerCapture?.(this.drag.pointer)
          this.drag = null
        },
        cancel() {
          if (!this.drag) return
          const {order} = this.drag
          this.finish()
          this.restore(order)
        },
        restore(order) {
          const byId = new Map(Array.from(this.el.children).map((li) => [li.dataset.id, li]))
          order.forEach((id) => byId.has(id) && this.el.appendChild(byId.get(id)))
        }
      }
    </script>
    """
  end

  # The current milestone first, then the others in their order (`Forge.Milestones.overview/1`
  # returns them in order and a current one is among them).
  defp ordered(%{milestones: entries}) do
    {current, others} = Enum.split_with(entries, & &1.milestone.current)
    current ++ others
  end

  # The milestones that are ordered: the open ones but the current, which is drawn first.
  defp movable(%{milestones: entries}),
    do: entries |> Enum.reject(& &1.milestone.current) |> Enum.map(& &1.milestone.id)

  defp first_open?(overview, entry), do: List.first(movable(overview)) == entry.milestone.id
  defp last_open?(overview, entry), do: List.last(movable(overview)) == entry.milestone.id

  @doc """
  Where a move of milestone `id` goes, worked out against the order the view draws: the current
  milestone is pinned first and takes no part, the others are in the order they are stored in. So
  *up one* is above the one drawn above it, and a card dropped above the current one lands first
  among the rest. `{:ok, to}` for `Forge.Milestones.move/4`, or `:same` where nothing would move:
  the current milestone, one that is not open here, or a move to where it already is.
  """
  @spec target(map(), String.t(), term()) :: {:ok, Forge.Milestones.to()} | :same
  def target(overview, id, to) do
    ids = movable(overview)

    case Enum.find_index(ids, &(&1 == id)) do
      nil -> :same
      index -> aim(ids, id, index, to, current_id(overview))
    end
  end

  defp current_id(%{milestones: entries}),
    do: Enum.find_value(entries, &(&1.milestone.current && &1.milestone.id))

  defp aim(ids, id, _index, :top, _current), do: before(ids, id, hd(ids))

  defp aim(ids, id, index, :up, _current) when index > 0,
    do: before(ids, id, Enum.at(ids, index - 1))

  defp aim(_ids, _id, 0, :up, _current), do: :same

  defp aim(ids, id, index, :down, _current) when index < length(ids) - 1,
    do: after_next(ids, id, index)

  defp aim(_ids, _id, _last, :down, _current), do: :same

  defp aim(ids, id, _index, :bottom, _current),
    do: if(List.last(ids) == id, do: :same, else: {:ok, :bottom})

  # Dropped above `other`: above the current one is first among the rest; above one that is not
  # drawn at all is for the operator to refuse.
  defp aim(ids, id, _index, {:before, other}, current) do
    cond do
      other == id -> :same
      other == current -> before(ids, id, hd(ids))
      other in ids -> before(ids, id, other)
      true -> {:ok, {:before, other}}
    end
  end

  defp before(ids, id, other) do
    if other == id or Enum.at(ids, Enum.find_index(ids, &(&1 == id)) + 1) == other,
      do: :same,
      else: {:ok, {:before, other}}
  end

  defp after_next(ids, _id, index) do
    case Enum.at(ids, index + 2) do
      nil -> {:ok, :bottom}
      following -> {:ok, {:before, following}}
    end
  end

  attr :entry, :map, required: true
  attr :overview, :map, required: true
  attr :options, :list, required: true
  attr :open, :list, required: true
  attr :drafts, :map, required: true
  attr :refusal, :map, default: nil
  attr :menu, :string, default: nil
  attr :project, :any, required: true
  attr :pinned, :boolean, required: true
  attr :first, :boolean, required: true
  attr :last, :boolean, required: true
  attr :full, :boolean, default: false

  defp card(assigns) do
    assigns = assign(assigns, :m, assigns.entry.milestone)

    ~H"""
    <article
      id={"ms-#{@m.id}"}
      data-id={@m.id}
      class={["ms-card", @m.current && "ms-card--current"]}
    >
      <div class="ms-head">
        <span
          :if={not @pinned}
          class="ms-handle"
          data-handle
          aria-hidden="true"
          title="Drag to reorder"
        >
          ⠿
        </span>
        <h3 class="ms-name">
          <.link :if={not @full} navigate={~p"/projects/#{@project.name}/milestones/#{@m.id}"}>
            {@m.name}
          </.link>
          <span :if={@full}>{@m.name}</span>
          <span :if={@m.current} class="ms-mark">current</span>
          <span :if={@m.closed_at} class="ms-mark">closed</span>
        </h3>
        <div :if={not @full} class="ms-actions">
          <.button
            type="button"
            variant="quiet"
            size="sm"
            phx-click="milestones:current"
            phx-value-id={if @m.current, do: "", else: @m.id}
          >
            {if @m.current, do: "Unmark", else: "Make current"}
          </.button>
          <%!-- The current milestone is drawn first whatever its place, so there is nowhere for it to
                go; the others are ordered among themselves. --%>
          <.button
            type="button"
            variant="quiet"
            size="sm"
            disabled={@pinned or @first}
            phx-click="milestones:move"
            phx-value-id={@m.id}
            phx-value-to="top"
            aria-label={"Move #{@m.name} to the top"}
          >
            Top
          </.button>
          <.button
            type="button"
            variant="quiet"
            size="sm"
            disabled={@pinned or @first}
            phx-click="milestones:move"
            phx-value-id={@m.id}
            phx-value-to="up"
            aria-label={"Move #{@m.name} up"}
          >
            ↑
          </.button>
          <.button
            type="button"
            variant="quiet"
            size="sm"
            disabled={@pinned or @last}
            phx-click="milestones:move"
            phx-value-id={@m.id}
            phx-value-to="down"
            aria-label={"Move #{@m.name} down"}
          >
            ↓
          </.button>
        </div>
      </div>
      <p :if={@m.description} class="ms-description">{@m.description}</p>
      <.bar progress={@entry.progress} id={"ms-bar-#{@m.id}"} />
      <p class="ms-progress" id={"ms-progress-#{@m.id}"}>{progress(@entry.progress)}</p>
      <p :if={@full} id="ms-usage" class="ms-progress">
        {Format.spent(@entry.usage) || "Nothing spent yet"}{if Format.spent(@entry.usage),
          do: " spent"}
      </p>
      <Actions.refused id={"ms-refusal-#{@m.id}"} refusal={@refusal} at={[{:milestone, @m.id}]} />

      <div :if={@full and @entry.top} id="ms-release-top" class="ms-top">
        <.button
          type="button"
          variant="outline"
          size="md"
          phx-click="milestones:release"
          phx-value-ticket={@entry.top.id}
        >
          Release the top ticket (#{@entry.top.number})
        </.button>
      </div>
      <p
        :if={@full and @entry.open == [] and not @entry.offers_close}
        id="ms-no-open"
        class="ms-empty"
      >
        No open ticket is in this milestone.
      </p>

      <div :if={@entry.offers_close} id={"ms-close-band-#{@m.id}"} class="ms-close-band">
        <p class="ms-empty">Everything in it is merged.</p>
        <.confirm
          id={"ms-close-offer-#{@m.id}"}
          label="Close milestone"
          act="Close it"
          sentence="Close this milestone? It leaves the backlog; reopening brings it back."
          size="md"
          phx-click="milestones:close"
          phx-value-id={@m.id}
        />
      </div>

      <.groups
        :if={is_nil(@m.closed_at)}
        id={"ms-rows-#{@m.id}"}
        list={@m.id}
        groups={@entry.groups}
        overview={@overview}
        options={@options}
        open={@open}
        refusal={@refusal}
        menu={@menu}
        project={@project}
        empty="No tickets yet. Put one here from its row, or choose this milestone when admitting."
      />

      <details :if={@entry.merged != []} class="ms-merged">
        <summary class="ticket-history-summary">
          <span class="ticket-history-mark" aria-hidden="true">▸</span>
          <.eyebrow>Merged · {length(@entry.merged)}</.eyebrow>
        </summary>
        <ol class="ms-merged-list">
          <li :for={t <- @entry.merged}>
            <.link navigate={~p"/tickets/#{@project.name}/#{t.number}"} class="ms-merged-row">
              <span class="ticket-row-number">#{t.number}</span>
              <span class="ms-title">{t.title}</span>
            </.link>
          </li>
        </ol>
      </details>

      <div :if={@full and @m.closed_at} class="ms-edit-actions">
        <.button
          type="button"
          variant="outline"
          size="md"
          phx-click="milestones:reopen"
          phx-value-id={@m.id}
        >
          Reopen
        </.button>
      </div>

      <%!-- Folded; what the reader does with it a patch leaves alone. --%>
      <details
        :if={is_nil(@m.closed_at)}
        id={"ms-editbox-#{@m.id}"}
        class="ms-edit"
        phx-mounted={ForgeWeb.Actions.keep_open()}
      >
        <summary class="ms-edit-summary">
          {if @full, do: "Rename, describe, mark current or close", else: "Rename, describe or close"}
        </summary>
        <form
          id={"ms-edit-#{@m.id}"}
          phx-change="draft:change"
          phx-submit="milestones:update"
          class="ms-edit-form"
        >
          <input type="hidden" name="draft" value={"ms-edit-#{@m.id}"} />
          <input type="hidden" name="milestone" value={@m.id} />
          <label class="ms-field">
            <span class="ui-field-label">Name</span>
            <input
              type="text"
              name="name"
              class="ui-field-input"
              autocomplete="off"
              value={Drafts.field(@drafts, "ms-edit-#{@m.id}", "name", @m.name)}
            />
          </label>
          <label class="ms-field">
            <span class="ui-field-label">Description</span>
            <textarea name="description" rows="3" class="ui-field-input">{Drafts.field(@drafts, "ms-edit-#{@m.id}", "description", @m.description || "")}</textarea>
          </label>
          <div class="ms-edit-actions">
            <.button type="submit" variant="outline" size="md">Save</.button>
            <%!-- The backlog's card has this in its head. --%>
            <.button
              :if={@full}
              type="button"
              variant="outline"
              size="md"
              phx-click="milestones:current"
              phx-value-id={if @m.current, do: "", else: @m.id}
            >
              {if @m.current, do: "Unmark current", else: "Make current"}
            </.button>
            <.confirm
              id={"ms-close-#{@m.id}"}
              label="Close"
              act="Close it"
              sentence="Close this milestone? Its open tickets move out of it, to the bottom of the tickets in none; reopening does not bring them back."
              size="md"
              phx-click="milestones:close"
              phx-value-id={@m.id}
            />
          </div>
        </form>
      </details>
    </article>
    """
  end

  # The bar of a milestone's progress: merged of open and merged. A figure beside it says the rest.
  attr :progress, :map, required: true
  attr :id, :string, required: true

  defp bar(assigns) do
    %{merged: merged, total: total} = assigns.progress
    assigns = assign(assigns, :percent, if(total == 0, do: 0, else: round(100 * merged / total)))

    ~H"""
    <div id={@id} class="ms-bar" role="img" aria-label={"#{@percent} percent merged"}>
      <span class="ms-bar-fill" style={"width: #{@percent}%"}></span>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :list, :string, required: true
  attr :groups, :list, required: true
  attr :overview, :map, required: true
  attr :options, :list, required: true
  attr :open, :list, required: true
  attr :refusal, :map, default: nil
  attr :menu, :string, default: nil
  attr :project, :any, required: true
  attr :empty, :string, required: true

  # The priority groups of one milestone (or of none), each its own list in its own order.
  defp groups(assigns) do
    ~H"""
    <p :if={@groups == []} class="ms-empty">{@empty}</p>
    <div :for={g <- @groups} id={"#{@id}-#{g.priority}"} class="ms-group">
      <.eyebrow>{priority_label(g.priority)} · {length(g.tickets)}</.eyebrow>
      <.rows
        id={"#{@id}-#{g.priority}-rows"}
        tickets={g.tickets}
        overview={@overview}
        options={@options}
        open={@open}
        refusal={@refusal}
        menu={@menu}
        project={@project}
      />
    </div>
    """
  end

  attr :id, :string, required: true
  attr :tickets, :list, required: true
  attr :overview, :map, required: true
  attr :options, :list, required: true
  attr :open, :list, required: true
  attr :refusal, :map, default: nil
  attr :menu, :string, default: nil
  attr :project, :any, required: true

  # One list of rows in priority order. `data-key` and `data-event` are what the drag hook pushes.
  defp rows(assigns) do
    ~H"""
    <ol
      id={@id}
      class="ms-rows"
      phx-hook=".SortableRows"
      data-key="ticket"
      data-event="milestones:drag"
    >
      <li
        :for={{t, index} <- Enum.with_index(@tickets)}
        id={"#{@id}-#{t.number}"}
        data-id={t.id}
        class={["ms-row", Forge.Tickets.Ticket.held?(t) && "ms-row--held"]}
      >
        <span class="ms-handle" data-handle aria-hidden="true" title="Drag to reorder">⠿</span>
        <div class="ms-row-body">
          <.link navigate={~p"/tickets/#{@project.name}/#{t.number}"} class="ms-row-link">
            <span class="ticket-row-number">#{t.number}</span>
            <span class="ms-title">{t.title}</span>
          </.link>
          <div class="ms-row-meta">
            <span class="ms-state">{t.state}</span>
            <span :if={t.status == :stuck} class="ms-flag ms-flag--stuck">stuck</span>
            <span :if={Forge.Tickets.Ticket.held?(t)} class="ms-flag ms-flag--held">
              {if Forge.Tickets.Ticket.taken_over?(t),
                do: "taken over · #{t.holder || "someone"}",
                else: "on hold"}
            </span>
            <span :if={@overview.waiting[t.id]} class="ms-waits ms-waits--you">
              waiting on you: {@overview.waiting[t.id]}
            </span>
            <span :if={@overview.held_waiting[t.id]} class="ms-waits">
              {@overview.held_waiting[t.id]} waiting
            </span>
            <span :if={waits_on(@overview, t) != []} class="ms-waits ms-waits--on">
              waits on {numbers(waits_on(@overview, t))}
            </span>
            <span :if={@overview.marks[t.id]} class="ms-waits ms-waits--below">
              {numbers(@overview.marks[t.id])} is placed below it
            </span>
            <span :if={release_words(t)} class="ms-waits">{release_words(t)}</span>
          </div>
          <Actions.refused id={"ms-row-refusal-#{t.id}"} refusal={@refusal} at={[{:row, t.id}]} />
        </div>
        <div class="ms-row-actions">
          <.button
            :if={Forge.Tickets.Ticket.held?(t)}
            type="button"
            variant="outline"
            size="sm"
            disabled={blocked?(@overview, t)}
            title={
              blocked?(@overview, t) &&
                "It has never started and waits on #{numbers(waits_on(@overview, t))}"
            }
            phx-click="milestones:release"
            phx-value-ticket={t.id}
          >
            {if Forge.Tickets.Ticket.taken_over?(t), do: "Hand back", else: "Release"}
          </.button>
          <%!-- Which menu is open is the page's: only that one draws the dependency picker, whose
                select lists every other ticket of the project — drawn on each row it would grow
                with the square of the backlog. --%>
          <details class="ms-menu" id={"ms-menu-#{t.id}"} open={@menu == t.id}>
            <summary
              class="ms-menu-summary"
              aria-label={"More for ##{t.number}"}
              phx-click="backlog:menu"
              phx-value-ticket={t.id}
            >
              ⋯
            </summary>
            <div class="ms-menu-body">
              <div class="ms-menu-moves">
                <.move ticket={t} to="top" label="Move to the top" disabled={index == 0}>Top</.move>
                <.move ticket={t} to="up" label="Move up one" disabled={index == 0}>↑</.move>
                <.move
                  ticket={t}
                  to="down"
                  label="Move down one"
                  disabled={index == length(@tickets) - 1}
                >
                  ↓
                </.move>
              </div>
              <form phx-change="milestones:place" phx-auto-recover="ignore" class="ms-place">
                <input type="hidden" name="ticket" value={t.id} />
                <label class="ms-field">
                  <span class="ui-field-label">Move to</span>
                  <select name="milestone" class="ui-field-input" aria-label={"Move ##{t.number} to"}>
                    <option value="" selected={t.milestone_id == nil}>No milestone</option>
                    <option :for={m <- @open} value={m.id} selected={m.id == t.milestone_id}>
                      {m.name}
                    </option>
                  </select>
                </label>
              </form>
              <form phx-change="set-priority" phx-auto-recover="ignore" class="ms-place">
                <input type="hidden" name="ticket" value={t.id} />
                <label class="ms-field">
                  <span class="ui-field-label">Priority</span>
                  <select
                    name="priority"
                    class="ui-field-input"
                    aria-label={"Priority of ##{t.number}"}
                  >
                    <option
                      :for={p <- [:high, :normal, :low]}
                      value={p}
                      selected={t.priority == p}
                    >
                      {priority_label(p)}
                    </option>
                  </select>
                </label>
              </form>
              <DependsOn.picker
                :if={@menu == t.id}
                id={"ms-depends-#{t.id}"}
                chosen={@overview.waits[t.id] || []}
                options={Enum.reject(@options, &(&1.id == t.id))}
                add="add-dependency"
                remove="remove-dependency"
                values={%{"ticket" => t.id}}
              />
            </div>
          </details>
        </div>
      </li>
    </ol>
    """
  end

  attr :ticket, :map, required: true
  attr :to, :string, required: true
  attr :label, :string, required: true
  attr :disabled, :boolean, default: false
  slot :inner_block, required: true

  defp move(assigns) do
    ~H"""
    <.button
      type="button"
      variant="quiet"
      size="sm"
      disabled={@disabled}
      phx-click="milestones:ticket_move"
      phx-value-ticket={@ticket.id}
      phx-value-to={@to}
      aria-label={"#{@label}: ##{@ticket.number}"}
    >
      {render_slot(@inner_block)}
    </.button>
    """
  end

  # The open tickets a ticket waits on, as the overview read them.
  defp waits_on(overview, ticket),
    do: Enum.filter(overview.waits[ticket.id] || [], &Forge.Tickets.Dependencies.blocking?/1)

  defp numbers(waits_or_numbers),
    do:
      Enum.map_join(waits_or_numbers, ", ", fn
        %{number: number} -> "##{number}"
        number -> "##{number}"
      end)

  # Release is refused for a ticket that has never started and waits on an open ticket; the row
  # says so rather than letting the press fail.
  defp blocked?(overview, ticket) do
    Forge.Tickets.Ticket.held?(ticket) and ticket.takeover_id == nil and
      not MapSet.member?(overview.started, ticket.id) and waits_on(overview, ticket) != []
  end

  # What a held ticket does when released, in the words the page uses for the hold.
  defp release_words(%{held_at: nil}), do: nil

  defp release_words(ticket) do
    case Forge.Engine.waiting_on_release(ticket) do
      {:transition, _from, to, _outcome} -> "moves to #{to} when released"
      {:entry, state} -> "starts #{state} when released"
      nil -> nil
    end
  end

  @doc "The figure beside a milestone's name: merged out of open and merged, and what is open."
  @spec progress(map()) :: String.t()
  def progress(%{merged: merged, total: total, on_hold: on_hold, in_flight: in_flight}) do
    "#{merged} of #{total} merged · #{on_hold} on hold · #{in_flight} in flight"
  end
end
