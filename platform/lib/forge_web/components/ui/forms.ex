defmodule ForgeWeb.UI.Forms do
  @moduledoc """
  The form primitives (`docs/design/ui/design_system/components/forms/`, `docs/design/ui.md`
  § Components) other than the field itself, which is `ForgeWeb.CoreComponents.input/1`: the
  segmented switch, the choice row, the stepper and the composer.

  Every one of them is a real form control — a radio, a checkbox, a number, a textarea — so a
  form's `phx-change` sees it and a reconnect restores it (`docs/design/ui.md` § A reconnect is
  not a reload). None of them submits but the composer's send.

  Styles are in `assets/css/components.css` under the same names.
  """
  use Phoenix.Component

  alias Phoenix.LiveView.JS

  @doc """
  An equal-width switch of 2–4 short, mutually exclusive options (`forms/Segmented`): API access,
  effort, *Admit as*, sub-views. Never wraps.

  With a `name`, each option is a radio in the form, and the selected one follows the radio
  rather than waiting for the server. Without one, each option is a button sending `on_select`
  with `phx-value-value`, for a switch that is not part of a form. The button carries the same
  `value` too: LiveView sends a clicked button's own `value` over `phx-value-value`, so a button
  without one sent `""` in a real browser, which no `render_click` in a test reproduces.

  `options` are strings, `{label, value}` pairs, or `{label, value, count}` triples: a count is
  drawn as the grey count bubble beside its label, never run into it (`Open 8Admitted 1` read as
  one word), and a zero as a muted bubble.
  """
  attr :id, :string, default: nil
  attr :name, :string, default: nil
  attr :options, :list, required: true
  attr :value, :any, default: nil
  attr :on_select, :any, default: nil
  attr :size, :string, default: "lg", values: ~w(lg md sm xs)
  attr :rest, :global

  def segmented(assigns) do
    assigns = assign(assigns, :options, Enum.map(assigns.options, &option/1))

    ~H"""
    <div id={@id} role="radiogroup" class={["ui-seg", @size != "lg" && "ui-seg--#{@size}"]} {@rest}>
      <%= if @name do %>
        <label :for={{label, value, count} <- @options} class="ui-seg-opt">
          <input
            type="radio"
            class="sr-only"
            name={@name}
            value={value}
            checked={to_string(value) == to_string(@value)}
          />{label}<.seg_count count={count} />
        </label>
      <% else %>
        <button
          :for={{label, value, count} <- @options}
          type="button"
          role="radio"
          class="ui-seg-opt"
          aria-checked={to_string(to_string(value) == to_string(@value))}
          phx-click={@on_select}
          value={value}
          phx-value-value={value}
        >
          {label}<.seg_count count={count} />
        </button>
      <% end %>
    </div>
    """
  end

  defp option({label, value, count}), do: {label, value, count}
  defp option({label, value}), do: {label, value, nil}
  defp option(label), do: {label, label, nil}

  attr :count, :any, required: true

  defp seg_count(%{count: nil} = assigns), do: ~H""

  defp seg_count(assigns) do
    ~H"""
    <ForgeWeb.UI.Data.count_bubble value={@count} muted={@count == 0} />
    """
  end

  @doc """
  A visible choice as a full-width row (`forms/ChoiceRow`): an answer, a way forward, a git scope.
  A radio, or a checkbox with `multi`. **It selects and never commits** — it is a form input, not
  a button, and the dock's button is what commits (`docs/design/ui.md` § The affordance rule).

  52px with a `detail`, 46 without, 32 at `desk` size. `recommended` adds the badge.
  """
  attr :id, :string, default: nil
  attr :name, :string, required: true
  attr :value, :any, required: true
  attr :label, :string, required: true
  attr :detail, :string, default: nil
  attr :selected, :boolean, default: false
  attr :recommended, :boolean, default: false
  attr :multi, :boolean, default: false
  attr :desk, :boolean, default: false
  attr :rest, :global, include: ~w(disabled form), doc: "for the input: phx-click, disabled"

  def choice_row(assigns) do
    ~H"""
    <label
      for={@id}
      class={[
        "ui-choice",
        @multi && "ui-choice--multi",
        @detail && !@desk && "ui-choice--detail",
        @desk && "ui-choice--desk"
      ]}
    >
      <input
        id={@id}
        type={if @multi, do: "checkbox", else: "radio"}
        class="sr-only"
        name={@name}
        value={@value}
        checked={@selected}
        {@rest}
      />
      <span class="ui-choice-mark" aria-hidden="true" />
      <span class="ui-choice-text">
        <span class="ui-choice-label">{@label}</span>
        <span :if={@detail} class="ui-choice-detail">{@detail}</span>
      </span>
      <span :if={@recommended} class="ui-badge">recommended</span>
    </label>
    """
  end

  @doc """
  A small integer (`forms/Stepper`): days, max machines, idle minutes. The value is a number input
  in the form; − and + step it in the browser and fire `input`, so the form's `phx-change` runs
  as if it had been typed (`forge:step` in `assets/js/app.js`). `min` and `max` bound both.
  """
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :value, :integer, default: 0
  attr :min, :integer, default: 0
  attr :max, :integer, default: 999
  attr :desk, :boolean, default: false
  attr :label, :string, default: nil, doc: "for assistive technology, when no label is beside it"
  attr :rest, :global, include: ~w(disabled form)

  def stepper(assigns) do
    ~H"""
    <span class={["ui-stepper", @desk && "ui-stepper--desk"]}>
      <button
        type="button"
        class="ui-stepper-btn"
        aria-label="Less"
        phx-click={step(@id, -1)}
        disabled={@rest[:disabled]}
      >
        −
      </button>
      <input
        id={@id}
        type="number"
        inputmode="numeric"
        class="ui-stepper-value"
        name={@name}
        value={@value}
        min={@min}
        max={@max}
        step="1"
        aria-label={@label}
        {@rest}
      />
      <button
        type="button"
        class="ui-stepper-btn"
        aria-label="More"
        phx-click={step(@id, 1)}
        disabled={@rest[:disabled]}
      >
        +
      </button>
    </span>
    """
  end

  defp step(id, by), do: JS.dispatch("forge:step", to: "#" <> id, detail: %{by: by})

  @doc """
  The reply composer (`forms/Composer`), 64px: a round field with send as an icon inside it,
  **never a filled button**, so a message never looks like a decision. Send is only ever Send: a
  message sent while the agent works waits for its turn, and interrupting is a button on the queued
  message (`docs/design/ui.md` § Talk).

  The `lead` slot is drawn inside the field, left of the text, mirroring send: the paperclip that
  attaches files (`ForgeWeb.UI.Attach.clip/1`, § Attaching files). The text keeps its own column, so
  it never runs under it, and with the slot empty the field is what it was.

  Draw it inside the caller's form; send submits it. The field grows from one line to six and
  then scrolls inside itself. **Enter sends on a keyboard and ends a line on a phone**
  (`enter={:send}`), or always ends a line (`enter={:newline}`) where the box is one field of a
  larger form; shift-Enter always ends a line, and an input method's Enter is never a send.
  """
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :value, :string, default: nil
  attr :placeholder, :string, default: "Reply to the agent"
  attr :enter, :atom, values: [:send, :newline], default: :send
  attr :disabled, :boolean, default: false
  attr :label, :string, default: nil, doc: "for assistive technology; the placeholder otherwise"
  attr :rest, :global, doc: "for the textarea: phx-debounce"
  slot :lead, doc: "inside the field, left of the text"

  def composer(assigns) do
    ~H"""
    <div class="ui-composer">
      <div class={["ui-composer-field", @lead != [] && "ui-composer-field--lead"]}>
        {render_slot(@lead)}
        <textarea
          id={@id}
          name={@name}
          rows="1"
          phx-hook=".Composer"
          data-newline-on={newline_on(@enter)}
          data-max-lines="6"
          placeholder={@placeholder}
          aria-label={@label || @placeholder}
          disabled={@disabled}
          class="ui-composer-input"
          {@rest}
        >{@value}</textarea>
        <button
          type="submit"
          class="ui-composer-send"
          aria-label="Send"
          disabled={@disabled}
        >
          <svg
            width="18"
            height="18"
            viewBox="0 0 18 18"
            fill="none"
            stroke="currentColor"
            stroke-width="1.6"
            stroke-linecap="round"
            stroke-linejoin="round"
            aria-hidden="true"
          >
            <path d="M9 14V4M4.5 8.5 9 4l4.5 4.5" />
          </svg>
        </button>
      </div>
    </div>

    <script :type={Phoenix.LiveView.ColocatedHook} name=".Composer">
      export default {
        mounted() {
          this.coarse = window.matchMedia(this.el.dataset.newlineOn)

          this.el.addEventListener("keydown", (event) => {
            if (event.key !== "Enter" || event.shiftKey) return

            // An input method editor uses Enter to commit the character being composed. Sending
            // then would send half a word, so composition always wins.
            if (event.isComposing || event.keyCode === 229) return

            // A phone, or a box that is one field of a larger form (`all`): Enter is how a line
            // is ended, and Send is how a message is sent. No ExUnit test can press a key, so
            // deleting this line fails nothing there; what the tests pin is the query it reads,
            // `data-newline-on`.
            if (this.coarse.matches) return

            event.preventDefault()
            this.el.form?.requestSubmit()
          })

          // Typing at the end keeps the caret's line in sight: the measure below throws the box's
          // scroll away and puts it back, and a caret at the end is where it belongs.
          this.el.addEventListener("input", () => {
            const atEnd = this.el.selectionStart === this.el.value.length
            this.fit()
            if (atEnd && this.el.scrollHeight > this.el.clientHeight) this.el.scrollTop = this.el.scrollHeight
            this.clear()
            requestAnimationFrame(() => this.clear())
          })

          // The frame's height changes when the keyboard comes and goes, with no keystroke and no
          // patch: a measure taken in the middle of that move would stand until the next one.
          this.refit = () => this.fit()
          window.visualViewport?.addEventListener("resize", this.refit)
          this.frame = document.getElementById("frame")
          if (this.frame && window.ResizeObserver) {
            this.watch = new ResizeObserver(this.refit)
            this.watch.observe(this.frame)
          }
          this.fit()
        },

        updated() { this.fit() },

        destroyed() {
          window.visualViewport?.removeEventListener("resize", this.refit)
          this.watch?.disconnect()
        },

        // The box's foot stays above the dock, which sticks over the scroller's foot: the box has
        // just grown by a line, after the browser scrolled to the caret, and the scroller is the
        // nearest ancestor that scrolls. A box inside the dock is already above its own foot.
        clear() {
          const dock = document.getElementById("frame-composer")
          if (!dock || dock.contains(this.el) || document.activeElement !== this.el) return

          const over = this.el.getBoundingClientRect().bottom - (dock.getBoundingClientRect().top - 8)
          if (over <= 0) return

          let scroller = this.el.parentElement
          while (scroller && !/(auto|scroll)/.test(getComputedStyle(scroller).overflowY)) scroller = scroller.parentElement
          if (scroller) scroller.scrollTop += over
        },

        // The most the box may be: six lines, or the room the frame leaves it — the frame less the
        // top bar, the strip where it is shown and the rest of the dock — and never less than a
        // line. The content gives way, never the composer (`docs/design/ui.md` § The phone).
        most(lines, edges, line) {
          const sixLines = line * lines + edges
          const frame = this.frame || document.getElementById("frame")
          if (!frame) return sixLines

          const top = document.getElementById("frame-top")?.offsetHeight || 0
          const strip = document.querySelector(".frame-strip")?.offsetHeight || 0
          const dock = this.el.closest("#frame-composer")
          const others = dock ? Math.max(0, dock.offsetHeight - this.el.offsetHeight) : 0
          const room = frame.clientHeight - top - strip - others

          return Math.max(line + edges, Math.min(sixLines, room))
        },

        // From one line to six, then it scrolls inside itself. Setting the height to `auto` to
        // measure drops the box's scroll position, so it is kept across the measure: past six
        // lines the box otherwise showed its first lines under a caret on the last.
        fit() {
          const el = this.el
          const style = getComputedStyle(el)
          const borders = parseFloat(style.borderTopWidth) + parseFloat(style.borderBottomWidth)
          const edges = parseFloat(style.paddingTop) + parseFloat(style.paddingBottom) + borders
          const most = this.most(Number(el.dataset.maxLines), edges, parseFloat(style.lineHeight))
          const scrolled = el.scrollTop

          el.style.height = "auto"
          const wanted = el.scrollHeight + borders
          el.style.height = `${Math.min(wanted, most)}px`
          el.style.overflowY = wanted > most ? "auto" : "hidden"
          el.scrollTop = scrolled
        }
      }
    </script>
    """
  end

  @doc """
  One submit button with a menu beside it (`docs/design/ui.md` § Creating things): the **face** is
  the choice that is made when the button is pressed — *Start now* — and the menu holds the others.

  `face` is `%{label, name, value}`: a submit button sending `name=value`. Each of `items` is
  `%{id, label, name, value}` and, with `click` set, `%{id, label, value, click}`: without `click`
  it is a submit button of its own, so that choosing it admits at once (the proposal reader, the
  bulk bar), and `disabled: true` greys it (`title` says why); with `click` it is a plain button that sends that event with `phx-value-how`, which
  changes what the face says and sends (the ticket form, whose *Outside work* adds a field). The
  menu is a native `<details>`, so it needs no script, and a patch closes it, which is what
  choosing wants. `up` opens it above the button, for one that sits at the foot of the screen.
  """
  attr :id, :string, required: true
  attr :face, :map, required: true
  attr :items, :list, required: true
  attr :up, :boolean, default: false
  attr :size, :string, default: "xl"
  attr :disabled, :boolean, default: false
  attr :busy, :string, default: nil, doc: "phx-disable-with on the face and the submit items"

  def split_submit(assigns) do
    ~H"""
    <div id={@id} class={["ui-split", @up && "ui-split--up"]}>
      <button
        id={"#{@id}-face"}
        type="submit"
        name={@face.name}
        value={@face.value}
        disabled={@disabled}
        phx-disable-with={@busy}
        class={["ui-btn", "ui-btn--outline", "ui-btn--#{@size}", "ui-split-face"]}
      >
        <span>{@face.label}</span>
      </button>
      <details class="ui-split-more">
        <summary
          id={"#{@id}-more"}
          class={["ui-btn", "ui-btn--outline", "ui-btn--#{@size}", "ui-split-toggle"]}
          aria-label="Other ways to admit"
          aria-disabled={to_string(@disabled)}
        >
          <span aria-hidden="true">▾</span>
        </summary>
        <div class="ui-split-menu" role="menu">
          <%= for item <- @items do %>
            <button
              :if={item[:click]}
              id={item.id}
              type="button"
              role="menuitem"
              class="ui-split-item"
              phx-click={item.click}
              phx-value-how={item.value}
            >
              {item.label}
            </button>
            <button
              :if={!item[:click]}
              id={item.id}
              type="submit"
              role="menuitem"
              name={item.name}
              value={item.value}
              disabled={@disabled or item[:disabled] == true}
              title={item[:title]}
              phx-disable-with={@busy}
              class="ui-split-item"
            >
              {item.label}
            </button>
          <% end %>
        </div>
      </details>
    </div>
    """
  end

  @doc """
  The media query under which Enter ends a line rather than sending: a coarse pointer (a phone)
  for `:send`, always for `:newline`. Read by the composer's hook from `data-newline-on`.
  """
  @spec newline_on(:send | :newline) :: String.t()
  def newline_on(:newline), do: "all"
  def newline_on(:send), do: "(pointer: coarse)"
end
