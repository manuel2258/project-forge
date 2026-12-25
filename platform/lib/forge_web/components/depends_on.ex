defmodule ForgeWeb.Components.DependsOn do
  @moduledoc """
  The picker of what a ticket waits on (`docs/design/ui.md` § The details, § Creating things): the
  tickets already chosen as chips, each with a remove button, and a select of the project's other
  tickets that adds one. One component for every place a dependency is named — a ticket's details,
  the new-ticket form, a proposal's reader and the queue's proposal — so each says the same
  words and none draws a second picker.

  It holds no state. The caller names the two events (`add`, `remove`) and the `values` that go with
  both (a ticket's id, a proposal's id), and answers them. A chip that no longer blocks (its ticket
  is merged) is drawn in the quiet ink and says so; a cancelled one says *cancelled*; nothing here is
  amber, because a ticket that waits on another waits on nobody who has to act.
  """

  use Phoenix.Component

  @doc "The words a chip says about the ticket it names."
  @spec state_word(atom() | nil) :: String.t() | nil
  def state_word(:done), do: "merged"
  def state_word(:cancelled), do: "cancelled"
  def state_word(_open), do: nil

  attr :id, :string, required: true
  attr :chosen, :list, default: [], doc: "`%{number, title, status}` of each ticket chosen"
  attr :options, :list, default: [], doc: "`%{number, title}` the select offers"
  attr :add, :string, required: true, doc: "the event a pick sends, with `number`"
  attr :remove, :string, required: true, doc: "the event a chip's remove sends, with `number`"
  attr :values, :map, default: %{}, doc: "sent with both events"
  attr :label, :string, default: "Depends on"
  attr :disabled, :boolean, default: false

  attr :inline, :boolean,
    default: false,
    doc:
      "drawn inside the caller's form: the select is a field named `depends_add` and no form of its own, " <>
        "and the caller folds a pick into its `depends` field with `fold/1`"

  def picker(assigns) do
    chosen = MapSet.new(assigns.chosen, & &1.number)
    assigns = assign(assigns, :left, Enum.reject(assigns.options, &(&1.number in chosen)))

    ~H"""
    <div id={@id} class="depends-on">
      <span class="ui-field-label">{@label}</span>
      <ul :if={@chosen != []} class="depends-chips">
        <li :for={c <- @chosen} class="depends-chip" id={"#{@id}-#{c.number}"}>
          <span class="depends-chip-text">
            <span class="font-mono">#{c.number}</span>
            <span :if={c[:title]} class="depends-chip-title">{c.title}</span>
            <span :if={state_word(c[:status])} class="depends-chip-state">
              {state_word(c[:status])}
            </span>
          </span>
          <button
            :if={not @disabled}
            type="button"
            class="depends-chip-remove"
            phx-click={@remove}
            phx-value-number={c.number}
            {values(@values)}
            aria-label={"Stop waiting on ##{c.number}"}
          >
            ×
          </button>
        </li>
      </ul>
      <p :if={@chosen == []} class="depends-none">Nothing. It can start whenever it is let.</p>
      <%!-- The select's id carries how many are chosen, so a pick draws a new one on "Wait on…". --%>
      <form
        :if={not @disabled and @left != [] and not @inline}
        phx-change={@add}
        phx-auto-recover="ignore"
        class="depends-add"
      >
        <input :for={{k, v} <- @values} type="hidden" name={k} value={v} />
        <select
          name="number"
          id={"#{@id}-add-#{length(@chosen)}"}
          class="ui-field-input"
          aria-label="Add a dependency"
        >
          <option value="">Wait on…</option>
          <option :for={o <- @left} value={o.number}>#{o.number} {o.title}</option>
        </select>
      </form>
      <div :if={not @disabled and @left != [] and @inline} class="depends-add">
        <select
          name="depends_add"
          id={"#{@id}-add-#{length(@chosen)}"}
          class="ui-field-input"
          aria-label="Add a dependency"
        >
          <option value="">Wait on…</option>
          <option :for={o <- @left} value={o.number}>#{o.number} {o.title}</option>
        </select>
      </div>
    </div>
    """
  end

  @doc """
  A form's `depends` field as numbers: a comma-separated list, anything that is not a whole number
  above zero dropped, each once.
  """
  @spec parse(String.t() | nil) :: [pos_integer()]
  def parse(text) when is_binary(text) do
    for part <- String.split(text, ","),
        {n, ""} <- [Integer.parse(String.trim(part))],
        n > 0,
        uniq: true,
        do: n
  end

  def parse(_other), do: []

  @doc "The numbers as the form's `depends` field holds them."
  @spec join([pos_integer()]) :: String.t()
  def join(numbers), do: Enum.join(numbers, ",")

  @doc """
  The params of a change event of a form that holds an inline picker, with a pick folded into its
  `depends` field: `depends_add` is the number just chosen, appended to `depends`, and gone from
  the params so no draft keeps it.
  """
  @spec fold(map()) :: map()
  def fold(%{"depends_add" => _add} = params) do
    {picked, params} = Map.pop(params, "depends_add")

    # A pick is one number, but the event is the browser's and may say anything: every number in it
    # is taken, and what is not one is dropped, so a crafted pick never takes the page down.
    case parse(picked) do
      [] -> params
      numbers -> Map.put(params, "depends", join(Enum.uniq(parse(params["depends"]) ++ numbers)))
    end
  end

  def fold(params), do: params

  @doc "Sets the `depends` field of the draft `form`, creating the draft where none is held."
  @spec set(Phoenix.LiveView.Socket.t(), String.t(), [pos_integer()]) ::
          Phoenix.LiveView.Socket.t()
  def set(socket, form, numbers) do
    drafts = Map.get(socket.assigns, :drafts, %{})
    held = Map.put(Map.get(drafts, form, %{}), "depends", join(numbers))
    Phoenix.Component.assign(socket, :drafts, Map.put(drafts, form, held))
  end

  # Extra `phx-value-*` attributes for a button, one per value.
  defp values(map), do: Map.new(map, fn {k, v} -> {"phx-value-#{k}", v} end)
end
