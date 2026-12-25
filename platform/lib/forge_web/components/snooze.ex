defmodule ForgeWeb.Components.Snooze do
  @moduledoc """
  What the screens draw for snoozing an item of one's own queue (`docs/design/ui.md` § Snoozing):
  the menu Later opens, a time said in the device's own clock, and the neutral band that says an
  item is snoozed.

  **The device reads the named times** — *1 hour*, *this evening*, *tomorrow* and a picked time —
  because forge keeps no time zone for anyone: the `.SnoozeMenu` hook works the moment out when a
  row is pressed and writes it, as one UTC instant, into the form's hidden `until` before it is sent.
  The server checks it is a real moment in the future (`Forge.Queue.Snoozes.parse/3`) and takes it
  as given. The clock times on the rows and in `back_at/1` are the device's too, with the server's
  UTC reading as the fallback until the hook runs.

  **State lives in the page**, in the map `ForgeWeb.Snoozing` keeps, shared by `ForgeWeb.QueueLive` and
  `ForgeWeb.TicketLive`; the menu's form (`form/1`) has an id and a
  `phx-change`, so a reconnect gives its picked time back (`docs/design/ui.md` § A reconnect is not a
  reload).
  """

  use ForgeWeb, :html

  # The times a person may choose, in the order the menu offers them, with the words each carries.
  @times [
    hour: "1 hour",
    four_hours: "4 hours",
    evening: "This evening",
    tomorrow: "Tomorrow",
    forever: "Until I bring it back"
  ]

  @doc "The named times, in the order the menu offers them: `[{choice, label}]`."
  @spec times() :: [{atom(), String.t()}]
  def times, do: @times

  attr :id, :string, required: true
  attr :open, :boolean, required: true, doc: "whether the menu is unfolded"
  attr :ref, :string, default: nil, doc: "the item's reference; nil for a ticket's every item"
  attr :ticket, :string, default: nil, doc: "the ticket's id, for the ticket page's menu"

  attr :skip, :boolean,
    default: true,
    doc: "whether *Skip for this pass* is offered (the queue's)"

  attr :picking, :boolean, default: false
  attr :at, :string, default: "", doc: "the date and time typed and not yet sent"
  attr :last, :atom, default: nil, doc: "the choice last made for this item"
  attr :refusal, :string, default: nil
  attr :label, :string, default: "Later"
  attr :mark, :string, default: "", doc: "what follows the label while the menu is folded"

  attr :variant, :string, default: "outline"
  attr :size, :string, default: "lg", doc: "the dock's height: Later is as tall as its neighbours"
  attr :fill, :boolean, default: false, doc: "takes the whole row, as the buttons around it"

  attr :all, :integer,
    default: nil,
    doc: "on a proposal: how many wait, for the rows that snooze all of them at once"

  attr :down, :boolean,
    default: false,
    doc: "the menu drops below its button, for one at the head of a panel (the details' row)"

  attr :rest, :global

  @doc """
  The button that opens the menu, and the menu above it (below it with `down`). The button reads *Later ▴* while the menu
  is open; a tap outside it, or Escape, folds the menu and changes nothing. In order: *Skip for this
  pass* with its line, a divider headed *Snooze until*, the times — the last choice first and tagged
  *last time*, each with the clock time it ends at in mono — and *Pick a time…*, which opens a date
  and time field and **Snooze**.
  """
  def anchor(assigns) do
    assigns = assign(assigns, times: ordered(assigns.last))

    ~H"""
    <div
      id={"#{@id}-anchor"}
      class={["snooze-anchor", @fill && "snooze-anchor--fill", @down && "snooze-anchor--down"]}
      phx-click-away={@open && "snooze:close"}
      phx-window-keydown={@open && "snooze:close"}
      phx-key="Escape"
    >
      <.button
        id={@id}
        type="button"
        variant={@variant}
        size={@size}
        phx-click="snooze:open"
        aria-expanded={to_string(@open)}
        aria-controls={@id <> "-menu"}
        {@rest}
      >
        {@label}{if @open, do: " ▴", else: @mark}
      </.button>
      <%!-- Not a form: the card of questions that Later sits in is one, and a form inside a form is
            not kept by a browser. The rows are the submit buttons of `form/1`'s form, by its id. --%>
      <div
        :if={@open}
        id={@id <> "-menu"}
        class="snooze-menu"
        phx-hook=".SnoozeMenu"
        data-form={@id <> "-form"}
      >
        <button
          :if={@skip}
          type="submit"
          form={@id <> "-form"}
          name="choice"
          value="skip"
          class="snooze-row"
        >
          <span class="snooze-row-main">
            <span>Skip for this pass</span>
            <span class="snooze-row-sub">back at the end of this pass</span>
          </span>
        </button>
        <p class="snooze-head">Snooze until</p>
        <button
          :for={{choice, label} <- @times}
          type="submit"
          form={@id <> "-form"}
          name="choice"
          value={choice}
          data-choice={choice}
          class="snooze-row"
        >
          <span class="snooze-row-main">
            <span>{label}</span>
            <span :if={choice == @last} class="snooze-last">last time</span>
          </span>
          <span :if={choice != :forever} class="snooze-at" data-at={choice}></span>
        </button>
        <button
          type="button"
          phx-click="snooze:pick"
          class="snooze-row"
          aria-expanded={to_string(@picking)}
        >
          <span class="snooze-row-main">
            <span>Pick a time…</span>
            <span :if={@last == :picked} class="snooze-last">last time</span>
          </span>
        </button>
        <div :if={@picking} class="snooze-pick">
          <input
            id={@id <> "-at"}
            type="datetime-local"
            form={@id <> "-form"}
            name="at"
            value={@at}
            aria-label="Date and time"
            class="snooze-field"
          />
          <button
            type="submit"
            form={@id <> "-form"}
            name="choice"
            value="picked"
            class="ui-btn ui-btn--primary ui-btn--md"
          >
            Snooze
          </button>
          <button
            :if={@all}
            type="submit"
            form={@id <> "-form"}
            name="choice"
            value="all:picked"
            class="ui-btn ui-btn--outline ui-btn--md"
          >
            Snooze all {@all}
          </button>
        </div>
        <div :if={@all} id={@id <> "-all"} class="snooze-all">
          <p class="snooze-head">All {@all} proposals in your queue</p>
          <button
            :if={@skip}
            type="submit"
            form={@id <> "-form"}
            name="choice"
            value="all:skip"
            class="snooze-row"
          >
            <span class="snooze-row-main"><span>Skip them for this pass</span></span>
          </button>
          <button
            :for={{choice, label} <- @times}
            type="submit"
            form={@id <> "-form"}
            name="choice"
            value={"all:#{choice}"}
            data-choice={choice}
            class="snooze-row"
          >
            <span class="snooze-row-main"><span>{label}</span></span>
            <span :if={choice != :forever} class="snooze-at" data-at={choice}></span>
          </button>
        </div>
        <.error_note :if={@refusal} id={@id <> "-refusal"} class="snooze-refusal">
          {@refusal}
        </.error_note>
      </div>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".SnoozeMenu">
      // The device reads the named times (`docs/design/ui.md` § Snoozing): each row's clock time is
      // written here, *this evening* is hidden from 18:00, and the moment the pressed row means is
      // worked out when it is pressed and written, in UTC, into the hidden `until` — before
      // LiveView serialises the form, whose own listener is on the window and runs after this one.
      const pad = (n) => String(n).padStart(2, "0")
      const clock = (d) => pad(d.getHours()) + ":" + pad(d.getMinutes())
      const day = (d) => d.toLocaleDateString("en-GB", {weekday: "short"})

      const at = (choice, now, picked) => {
        const d = new Date(now.getTime())
        switch (choice) {
          case "hour": return new Date(now.getTime() + 3600e3)
          case "four_hours": return new Date(now.getTime() + 4 * 3600e3)
          case "evening": d.setHours(18, 0, 0, 0); return d
          case "tomorrow": d.setDate(d.getDate() + 1); d.setHours(8, 0, 0, 0); return d
          case "picked": return picked ? new Date(picked) : null
          default: return null
        }
      }

      export default {
        mounted() {
          // The form is elsewhere in the page (`form/1`), the rows its submit buttons by `form=`.
          this.form = document.getElementById(this.el.dataset.form)
          this.stamp = (event) => {
            // A proposal's *all N* rows carry the same times under an `all:` prefix.
            const choice = event.submitter && event.submitter.value.replace(/^all:/, "")
            const until = this.form.querySelector("input[name=until]")
            const picked = this.el.querySelector("input[name=at]")
            const moment = at(choice, new Date(), picked && picked.value)
            until.value = moment && !isNaN(moment) ? moment.toISOString() : ""
          }
          if (this.form) this.form.addEventListener("submit", this.stamp)
          this.fill()
        },
        updated() { this.fill() },
        destroyed() { if (this.form) this.form.removeEventListener("submit", this.stamp) },
        fill() {
          const now = new Date()
          for (const el of this.el.querySelectorAll("[data-at]")) {
            const moment = at(el.dataset.at, now)
            el.textContent = el.dataset.at === "tomorrow"
              ? day(moment) + " " + clock(moment)
              : clock(moment)
          }
          for (const evening of this.el.querySelectorAll("[data-choice=evening]")) {
            evening.hidden = now.getHours() >= 18
          }
        }
      }
    </script>
    """
  end

  attr :id, :string, required: true, doc: "the anchor's id: the form is `<id>-form`"
  attr :open, :boolean, required: true
  attr :ref, :string, default: nil
  attr :ticket, :string, default: nil
  attr :picking, :boolean, default: false

  @doc """
  The form the menu's rows submit, drawn **outside** every other form — beside the anchor's
  container, not in it — and empty of anything to see: it carries what is not a row (the item, the
  ticket, the moment the hook writes) and the events, `phx-change` for a reconnect to give back what
  was typed and `phx-submit` for the choice.
  """
  def form(assigns) do
    ~H"""
    <form
      :if={@open}
      id={@id <> "-form"}
      hidden
      phx-change="snooze:change"
      phx-submit="snooze:choose"
    >
      <input type="hidden" name="item" value={@ref} />
      <input type="hidden" name="ticket" value={@ticket} />
      <input type="hidden" name="until" value="" />
      <input type="hidden" name="picking" value={to_string(@picking)} />
    </form>
    """
  end

  # The last choice first among the times, tagged by the caller; the rest as they come.
  defp ordered(nil), do: @times

  defp ordered(last) do
    {first, rest} = Enum.split_with(@times, fn {choice, _label} -> choice == last end)
    first ++ rest
  end

  attr :id, :string, required: true
  attr :until, :any, required: true, doc: "a DateTime, or nil for *until I bring it back*"
  attr :now, :any, required: true

  attr :prefix, :string,
    default: "",
    doc: "words before a time, never before *until you bring it back*"

  @doc """
  When a snooze ends, in the device's clock: `18:00` today, `Wed 08:00` within a week and a date
  beyond, with the server's UTC reading in the markup until the `.SnoozeTime` hook has run. Nil is
  *until you bring it back*.
  """
  def back_at(%{until: nil} = assigns) do
    ~H"""
    <span id={@id}>until you bring it back</span>
    """
  end

  def back_at(assigns) do
    ~H"""
    <span id={@id}>{@prefix}<time
      id={@id <> "-time"}
      datetime={DateTime.to_iso8601(@until)}
      phx-hook=".SnoozeTime"
    >{utc(@until, @now)}</time></span><script
      :type={Phoenix.LiveView.ColocatedHook}
      name=".SnoozeTime"
    >
      // The server cannot know the device's day, so it says UTC and this says it as the device reads it.
      const pad = (n) => String(n).padStart(2, "0")
      const words = (d) => {
        const now = new Date()
        const clock = pad(d.getHours()) + ":" + pad(d.getMinutes())
        if (d.toDateString() === now.toDateString()) return clock
        const days = (d - now) / 864e5
        if (days < 6) return d.toLocaleDateString("en-GB", {weekday: "short"}) + " " + clock
        return d.toLocaleDateString("en-GB", {day: "numeric", month: "short"}) + " " + clock
      }
      export default {
        mounted() { this.show() },
        updated() { this.show() },
        show() {
          const d = new Date(this.el.getAttribute("datetime"))
          if (!isNaN(d)) this.el.textContent = words(d)
        }
      }
    </script>
    """
  end

  # What the server can say before the device does: UTC, with the weekday when it is not today's.
  defp utc(until, now) do
    format = if DateTime.to_date(until) == DateTime.to_date(now), do: "%H:%M", else: "%a %H:%M"
    Calendar.strftime(until, format) <> " UTC"
  end

  attr :id, :string, required: true
  attr :until, :any, required: true, doc: "the earliest end among the snoozes, or nil"
  attr :now, :any, required: true

  attr :ref, :string,
    default: nil,
    doc: "the item's reference; nil on the ticket page, for every item"

  attr :refusal, :string, default: nil

  @doc """
  The neutral band that says the item, or the ticket's items, are snoozed (`docs/design/ui.md`
  § The ticket, § Snoozing): *Snoozed in your queue · back at 18:00*, *Only you: the others still
  see it waiting.* and **Bring back**. Never amber: nothing here waits on you for now.
  """
  def band(assigns) do
    ~H"""
    <ForgeWeb.UI.Feedback.band
      id={@id}
      class="ticket-hold ticket-snooze"
      title="Snoozed in your queue"
    >
      <:facts>
        <span class="ui-band-fact">
          ·&nbsp;<.back_at id={@id <> "-back"} until={@until} now={@now} prefix="back at " />
        </span>
        <span class="ui-band-fact">Only you: the others still see it waiting.</span>
      </:facts>
      <:actions>
        <.button
          id={@id <> "-bring-back"}
          type="button"
          variant="outline"
          size="md"
          phx-click="snooze:bring-back"
          phx-value-ref={@ref}
        >
          Bring back
        </.button>
      </:actions>
      <.error_note :if={@refusal} id={@id <> "-refusal"} class="snooze-refusal">
        {@refusal}
      </.error_note>
    </ForgeWeb.UI.Feedback.band>
    """
  end
end
