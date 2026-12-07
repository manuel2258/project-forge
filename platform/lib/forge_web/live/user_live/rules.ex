defmodule ForgeWeb.UserLive.Rules do
  @moduledoc """
  The viewer's credential rules and rulesets (`docs/design/ui.md` § Credential rules,
  `docs/design/credentials.md` § Rules and rulesets): two tabs, and an editor for each that takes
  the column's place.

  **Everything here is the viewer's and nobody else's.** Every read and write goes through
  `Forge.Credentials.Rules`, which scopes by the acting user; the id of what is being edited is held
  by the server (it came from the address and was read as the viewer's), never taken from a form.
  An address naming somebody else's rule or ruleset is the not-found page.

  **A draft is the form as it came off the wire**, kind and order included, so that a rejoin's
  replayed change puts back what was typed (`ui.md` § A reconnect is not a reload): the editors are
  forms with an id and a `phx-change`, and the ruleset's order lives in hidden inputs of its form.
  """

  use ForgeWeb, :live_view

  alias Forge.Credentials.{Condition, Priority, Rules}
  alias Forge.Projects
  alias ForgeWeb.Format

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      section="You"
      flash={@flash}
      current_scope={@current_scope}
      frame={@frame}
      capacity={@capacity}
      title="Credential rules"
      subline="When each of your credentials is preferred"
      context={{"You", ~p"/users/settings"}}
      back={{"You", ~p"/users/settings"}}
      measure="34rem"
    >
      <section :if={is_nil(@editor)} id="credential-rules" class="you-section">
        <.link navigate={~p"/users/settings"} class="settings-back">‹ You</.link>
        <p class="you-lede">
          When each of your credentials is preferred. A credential follows one ruleset; the first
          of its rules that holds sets its priority, lower tried first, or switches it off. Days
          and hours are UTC.
        </p>

        <div class="ui-seg ui-seg--md" role="tablist">
          <.link
            patch={~p"/users/settings/rules"}
            id="rules-tab-rulesets"
            class="ui-seg-opt"
            aria-current={@tab == "rulesets" && "page"}
          >
            Rulesets
          </.link>
          <.link
            patch={~p"/users/settings/rules?tab=rules"}
            id="rules-tab-rules"
            class="ui-seg-opt"
            aria-current={@tab == "rules" && "page"}
          >
            Rules
          </.link>
        </div>

        <.empty :if={@tab == "rulesets" and @rulesets == []} id="rulesets-empty" ruleset_too />
        <.empty :if={@tab == "rules" and @rules == []} id="rules-empty" />

        <ul :if={@tab == "rulesets" and @rulesets != []} id="rulesets" class="you-credentials">
          <li
            :for={%{ruleset: ruleset, rules: rules, credentials: followers} <- @rulesets}
            id={"ruleset-#{ruleset.id}"}
            class="you-credential"
          >
            <div class="you-credential-head">
              <span class="you-credential-name" title={ruleset.name}>{ruleset.name}</span>
              <span class="you-credential-fact">
                {Format.counted(length(rules), "rule")} · {followed(followers)}
              </span>
            </div>
            <ol class="rules-list">
              <li :for={{rule, n} <- Enum.with_index(rules, 1)} class="rules-row">
                <span class="rules-n">{n}</span>
                <span class="rules-text">
                  <b class="rules-name" title={rule.name}>{rule.name}</b>
                  <span class="rules-sentence">{Priority.sentence(rule, @names)}</span>
                </span>
              </li>
            </ol>
            <div class="you-credential-actions">
              <.button
                patch={~p"/users/settings/rules?ruleset=#{ruleset.id}"}
                size="sm"
              >
                Edit
              </.button>
            </div>
          </li>
        </ul>
        <div :if={@tab == "rulesets" and @rulesets != []} class="you-credential-actions">
          <.button
            id="new-ruleset"
            patch={~p"/users/settings/rules?ruleset=new"}
            size="md"
          >
            + New ruleset
          </.button>
        </div>

        <ul :if={@tab == "rules" and @rules != []} id="rules" class="you-credentials">
          <li
            :for={%{rule: rule, rulesets: held} <- @rules}
            id={"rule-#{rule.id}"}
            class="you-credential"
          >
            <div class="you-credential-head">
              <span class="you-credential-name" title={rule.name}>{rule.name}</span>
              <span class="you-credential-fact">{held_by(held)}</span>
            </div>
            <span class="rules-sentence">{Priority.sentence(rule, @names)}</span>
            <div class="you-credential-actions">
              <.button
                patch={~p"/users/settings/rules?rule=#{rule.id}"}
                size="sm"
              >
                Edit
              </.button>
            </div>
          </li>
        </ul>
        <div :if={@tab == "rules" and @rules != []} class="you-credential-actions">
          <.button
            id="new-rule"
            patch={~p"/users/settings/rules?rule=new"}
            size="md"
          >
            + New rule
          </.button>
        </div>
      </section>

      <section :if={@editor && @editor.type == :rule} id="rule-editor" class="you-section">
        <.link patch={~p"/users/settings/rules?tab=rules"} class="settings-back tok-back">
          ‹ Credential rules
        </.link>
        <h2 class="you-form-title">{if @editor.id, do: "Edit rule", else: "New rule"}</h2>
        <.notice :if={@refusal} id="refusal" tone="danger" title="Not deleted">
          <p>
            This rule is in the {if length(@refusal) == 1, do: "ruleset", else: "rulesets"}
            <.named names={@refusal} />. Take it out of {them(@refusal)} first.
          </p>
        </.notice>
        <.rule_form d={@draft} errors={@errors} editor={@editor} projects={@projects} />
      </section>

      <section :if={@editor && @editor.type == :ruleset} id="ruleset-editor" class="you-section">
        <.link patch={~p"/users/settings/rules"} class="settings-back tok-back">
          ‹ Credential rules
        </.link>
        <h2 class="you-form-title">{if @editor.id, do: "Edit ruleset", else: "New ruleset"}</h2>
        <.notice :if={@refusal} id="refusal" tone="danger" title="Not deleted">
          <p>
            This ruleset is followed by
            <.named names={@refusal} />. Choose another ruleset for {them(@refusal)} first.
          </p>
        </.notice>
        <.ruleset_form
          d={@draft}
          errors={@errors}
          editor={@editor}
          by_id={@rules_by_id}
          names={@names}
          offered={@offered}
        />
      </section>
    </Layouts.app>
    """
  end

  attr :id, :string, required: true
  attr :ruleset_too, :boolean, default: false, doc: "also offer a first ruleset"

  defp empty(assigns) do
    ~H"""
    <div id={@id} class="rules-empty">
      <p class="you-lede">
        Without a ruleset each credential is at priority 0, and a pool spreads its work by what each
        credential has used today. A <b>rule</b>
        says when a credential is preferred or switched off: on some days or hours, shortly before a
        window resets, in a project, for a chat or a model. A <b>ruleset</b>
        is rules in an order, and the first that holds decides.
      </p>
      <div class="you-credential-actions">
        <.button
          id={@id <> "-new"}
          patch={~p"/users/settings/rules?rule=new"}
          size="md"
        >
          + New rule
        </.button>
        <.button
          :if={@ruleset_too}
          id="new-ruleset"
          patch={~p"/users/settings/rules?ruleset=new"}
          size="md"
        >
          + New ruleset
        </.button>
      </div>
    </div>
    """
  end

  attr :names, :list, required: true

  # Names are the owner's text, shown as text with the whole of a long one in its title.
  defp named(assigns) do
    ~H"""
    <span :for={{name, i} <- Enum.with_index(@names)}><span :if={i > 0}>{joiner(i, @names)}</span><b
      class="rules-name-inline"
      title={name}
    >{name}</b></span>
    """
  end

  defp joiner(i, names), do: if(i == length(names) - 1, do: " and ", else: ", ")

  defp holders_sentence(holders) do
    all = if length(holders) == 1, do: "it", else: "all of them"

    "In #{Format.counted(length(holders), "ruleset")}, #{Enum.join(holders, ", ")}: " <>
      "a change applies to #{all} from the next pick."
  end

  defp them([_one]), do: "it"
  defp them(_several), do: "them"

  attr :d, :map, required: true
  attr :errors, :map, required: true
  attr :editor, :map, required: true
  attr :projects, :list, required: true

  defp rule_form(assigns) do
    assigns = assign(assigns, :kind, assigns.d["kind"] || "always")

    ~H"""
    <form id="rule-form" phx-change="rule:change" phx-submit="rule:save" class="you-form">
      <.input
        id="rule-name"
        name="rule[name]"
        value={@d["name"]}
        label="Name"
        mono
        autocomplete="off"
        errors={errs(@errors, "name")}
      />

      <.eyebrow>When</.eyebrow>
      <.input
        id="rule-kind"
        type="select"
        name="rule[kind]"
        value={@kind}
        label="Kind of condition"
        options={Enum.map(Condition.kinds(), fn {key, label} -> {label, key} end)}
        errors={errs(@errors, "kind")}
      />

      <div :if={@kind == "days"} id="rule-days" class="rules-fields">
        <input type="hidden" name="rule[days][]" value="" />
        <div class="rules-toggles" role="group" aria-label="Days">
          <label :for={{n, name} <- Condition.days()} class="ui-seg-opt rules-toggle rules-day">
            <input
              type="checkbox"
              class="sr-only"
              name="rule[days][]"
              value={n}
              checked={to_string(n) in List.wrap(@d["days"])}
            /><span>{String.slice(name, 0, 2)}</span>
          </label>
        </div>
        <.field_note id="rule-days-note" errors={errs(@errors, "days")} hint="UTC" />
      </div>

      <div :if={@kind == "hours"} id="rule-hours" class="rules-fields rules-pair">
        <.input
          id="rule-from"
          type="time"
          name="rule[from]"
          value={@d["from"]}
          label="From (UTC)"
          errors={errs(@errors, "from")}
        />
        <.input
          id="rule-to"
          type="time"
          name="rule[to]"
          value={@d["to"]}
          label="To, not included (UTC)"
          errors={errs(@errors, "to")}
          hint="An end before the start crosses midnight"
        />
      </div>

      <div :if={@kind == "dates"} id="rule-dates" class="rules-fields rules-pair">
        <.input
          id="rule-date-from"
          type="date"
          name="rule[date_from]"
          value={@d["date_from"]}
          label="From (UTC)"
          errors={errs(@errors, "date_from")}
        />
        <.input
          id="rule-date-to"
          type="date"
          name="rule[date_to]"
          value={@d["date_to"]}
          label="To, included"
          errors={errs(@errors, "date_to")}
        />
      </div>

      <div :if={@kind in ["resets_within", "window_used"]} id="rule-window" class="rules-fields">
        <.segmented
          name="rule[window]"
          size="md"
          value={@d["window"] || "five_hour"}
          options={Enum.map(Condition.windows(), fn {key, label} -> {label, key} end)}
        />
        <.field_note id="rule-window-note" errors={errs(@errors, "window")} />
      </div>

      <.input
        :if={@kind == "resets_within"}
        id="rule-within"
        name="rule[within]"
        value={@d["within"]}
        label="Within"
        mono
        autocomplete="off"
        hint="30m, 2h, 1d: up to 7d"
        errors={errs(@errors, "within")}
      />

      <div :if={@kind in ["window_used", "used_today"]} id="rule-op" class="rules-fields">
        <.segmented
          name="rule[op]"
          size="md"
          value={@d["op"] || "above"}
          options={[{"above", "above"}, {"below", "below"}]}
        />
        <.field_note id="rule-op-note" errors={errs(@errors, "op")} />
      </div>

      <.input
        :if={@kind == "window_used"}
        id="rule-percent"
        name="rule[percent]"
        value={@d["percent"]}
        label="Percent used"
        mono
        autocomplete="off"
        inputmode="numeric"
        hint="A whole number from 0 to 100"
        errors={errs(@errors, "percent")}
      />

      <.input
        :if={@kind == "used_today"}
        id="rule-tokens"
        name="rule[tokens]"
        value={@d["tokens"]}
        label="Weighted tokens used today"
        mono
        autocomplete="off"
        hint="800k, 4M, 84.2M"
        errors={errs(@errors, "tokens")}
      />

      <div :if={@kind == "project"} id="rule-project" class="rules-fields">
        <.segmented
          name="rule[project_op]"
          size="md"
          value={@d["project_op"] || "one_of"}
          options={[{"one of", "one_of"}, {"none of", "none_of"}]}
        />
        <input type="hidden" name="rule[projects][]" value="" />
        <div class="rules-toggles" role="group" aria-label="Projects">
          <label
            :for={{id, name} <- project_choices(@projects, @d["projects"])}
            class="ui-seg-opt rules-toggle"
          >
            <input
              type="checkbox"
              class="sr-only"
              name="rule[projects][]"
              value={id}
              checked={id in List.wrap(@d["projects"])}
            /><span title={name}>{name}</span>
          </label>
        </div>
        <.field_note id="rule-projects-note" errors={errs(@errors, "projects")} />
      </div>

      <div :if={@kind == "chat_or_job"} id="rule-chat-or-job" class="rules-fields">
        <.segmented
          name="rule[is]"
          size="md"
          value={@d["is"]}
          options={[{"a chat", "chat"}, {"a job", "job"}]}
        />
        <.field_note id="rule-is-note" errors={errs(@errors, "is")} />
      </div>

      <div :if={@kind == "model"} id="rule-model" class="rules-fields">
        <.segmented
          name="rule[model_op]"
          size="md"
          value={@d["model_op"] || "one_of"}
          options={[{"one of", "one_of"}, {"none of", "none_of"}]}
        />
        <.input
          id="rule-models"
          name="rule[models]"
          value={@d["models"]}
          label="Models"
          mono
          autocomplete="off"
          hint="Separated by commas. A job that names no model is in none of them."
          errors={errs(@errors, "models")}
        />
      </div>

      <p :if={@kind == "always"} id="rule-always-hint" class="ui-field-hint">
        With <b>always</b> the rule holds every time: put it last in a ruleset as its “otherwise”.
      </p>

      <.eyebrow>Then</.eyebrow>
      <.segmented
        name="rule[effect]"
        size="md"
        value={@d["effect"] || "priority"}
        options={[{"priority", "priority"}, {"off", "off"}]}
      />
      <div :if={(@d["effect"] || "priority") != "off"} class="rules-priority">
        <.stepper
          id="rule-priority"
          name="rule[priority]"
          value={@d["priority"] || "0"}
          min={0}
          max={99}
          label="Priority"
        />
        <span class="ui-field-hint">0 is tried first, 99 last</span>
      </div>
      <.error_note :if={errs(@errors, "priority") != []} id="rule-priority-error">
        {hd(errs(@errors, "priority"))}
      </.error_note>

      <p :if={@editor.holders != []} id="rule-holders" class="you-credential-fact">
        {holders_sentence(@editor.holders)}
      </p>

      <div class="rules-actions">
        <.button variant="primary" size="lg" phx-disable-with="Saving…">Save rule</.button>
        <.confirm
          :if={@editor.id}
          id="delete-rule"
          label="Delete"
          act="Delete it"
          sentence="Delete this rule? One that is in a ruleset is refused."
          phx-click="rule:delete"
        />
      </div>
    </form>
    """
  end

  attr :d, :map, required: true
  attr :errors, :map, required: true
  attr :editor, :map, required: true
  attr :by_id, :map, required: true
  attr :names, :map, required: true
  attr :offered, :list, required: true

  defp ruleset_form(assigns) do
    ids = Enum.filter(List.wrap(assigns.d["rules"]), &Map.has_key?(assigns.by_id, &1))
    rules = Enum.map(ids, &Map.fetch!(assigns.by_id, &1))
    assigns = assign(assigns, ids: ids, rules: rules)

    ~H"""
    <form id="ruleset-form" phx-change="ruleset:change" phx-submit="ruleset:save" class="you-form">
      <.input
        id="ruleset-name"
        name="ruleset[name]"
        value={@d["name"]}
        label="Name"
        mono
        autocomplete="off"
        errors={errs(@errors, "name")}
      />

      <.eyebrow>Rules · the first that holds decides</.eyebrow>
      <input :for={id <- @ids} type="hidden" name="ruleset[rules][]" value={id} />
      <ol id="ruleset-rules" class="rules-list">
        <li :for={{rule, n} <- Enum.with_index(@rules, 1)} id={"entry-#{rule.id}"} class="rules-row">
          <span class="rules-n">{n}</span>
          <span class="rules-text">
            <b class="rules-name" title={rule.name}>{rule.name}</b>
            <span class="rules-sentence">{Priority.sentence(rule, @names)}</span>
          </span>
          <button
            type="button"
            class="rules-move"
            aria-label={"Move #{rule.name} up"}
            phx-click="ruleset:up"
            phx-value-id={rule.id}
            disabled={n == 1}
          >
            ↑
          </button>
          <button
            type="button"
            class="rules-move"
            aria-label={"Move #{rule.name} down"}
            phx-click="ruleset:down"
            phx-value-id={rule.id}
            disabled={n == length(@rules)}
          >
            ↓
          </button>
          <button
            type="button"
            class="rules-move"
            aria-label={"Take #{rule.name} out"}
            phx-click="ruleset:remove"
            phx-value-id={rule.id}
          >
            ×
          </button>
        </li>
      </ol>
      <p :if={@rules == []} id="ruleset-none" class="you-credential-fact">No rules in it yet.</p>

      <div :if={@offered != []} class="rules-add">
        <select
          id="ruleset-add"
          name="ruleset[add]"
          aria-label="Add a rule"
          class="machine-select project-assign-select h-[46px]"
        >
          <option value="">add a rule…</option>
          <option :for={rule <- @offered} value={rule.id} selected={@d["add"] == rule.id}>
            {rule.name}
          </option>
        </select>
        <.button type="button" size="md" phx-click="ruleset:add">Add</.button>
      </div>
      <.error_note :if={errs(@errors, "rules") != []} id="ruleset-rules-error">
        {hd(errs(@errors, "rules"))}
      </.error_note>

      <p id="ruleset-otherwise" class="ui-field-hint">{otherwise(@rules)}</p>
      <p :if={@editor.id} id="ruleset-followers" class="you-credential-fact">
        Followed by {followers_text(@editor.credentials)}.
      </p>

      <div class="rules-actions">
        <.button variant="primary" size="lg" phx-disable-with="Saving…">Save ruleset</.button>
        <.confirm
          :if={@editor.id}
          id="delete-ruleset"
          label="Delete"
          act="Delete it"
          sentence="Delete this ruleset? Its rules stay."
          phx-click="ruleset:delete"
        />
      </div>
    </form>
    """
  end

  attr :id, :string, required: true
  attr :errors, :list, required: true
  attr :hint, :string, default: nil

  defp field_note(assigns) do
    ~H"""
    <.error_note :if={@errors != []} id={@id}>{hd(@errors)}</.error_note>
    <p :if={@errors == [] and @hint} class="ui-field-hint">{@hint}</p>
    """
  end

  defp errs(errors, field), do: errors |> Map.get(field) |> List.wrap()

  # -- sentences ---------------------------------------------------------------------------

  defp followed([]), do: "followed by no credential"
  defp followed(credentials), do: "followed by " <> Enum.map_join(credentials, ", ", & &1.name)

  defp held_by([]), do: "in no ruleset"
  defp held_by(held), do: "in " <> Enum.map_join(held, ", ", & &1.name)

  defp followers_text([]), do: "no credential"
  defp followers_text(names), do: Enum.join(names, ", ")

  # What the priority is when none of the rules holds, and when the last one is *always*, which is
  # what the ruleset's "otherwise" is.
  defp otherwise(rules) do
    case List.last(rules) do
      %{condition: %{"kind" => "always"}} = last ->
        "When none holds the priority is 0. Its last rule, #{last.name}, always holds, so here it is #{String.replace(Priority.effect_text(last), "priority ", "")}."

      _no_catch_all ->
        "When none holds the priority is 0."
    end
  end

  # The viewer's projects, and any a rule still names that they have left, so that it can be taken
  # out; the name of the second kind is not known and is not asked for.
  defp project_choices(projects, chosen) do
    known = Enum.map(projects, &{&1.id, &1.name})
    known_ids = Enum.map(known, &elem(&1, 0))

    gone =
      for id <- List.wrap(chosen),
          id not in ["", nil | known_ids],
          do: {id, "a project you are no longer in"}

    known ++ gone
  end

  # -- state ---------------------------------------------------------------------------------

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       tab: "rulesets",
       editor: nil,
       draft: %{},
       errors: %{},
       refusal: nil,
       rules: [],
       rulesets: [],
       rules_by_id: %{},
       offered: [],
       projects: [],
       names: %{}
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket = socket |> load() |> assign(errors: %{}, refusal: nil)

    cond do
      id = params["rule"] -> {:noreply, open_rule(socket, id)}
      id = params["ruleset"] -> {:noreply, open_ruleset(socket, id)}
      true -> {:noreply, assign(socket, editor: nil, tab: tab(params["tab"]))}
    end
  end

  defp tab("rules"), do: "rules"
  defp tab(_other), do: "rulesets"

  defp user(socket), do: socket.assigns.current_scope.user

  defp load(socket) do
    user = user(socket)
    rules = Rules.list_rules(user)
    projects = Projects.list(user)

    assign(socket,
      rules: rules,
      rulesets: Rules.list_rulesets(user),
      rules_by_id: Map.new(rules, &{&1.rule.id, &1.rule}),
      projects: projects,
      names: Map.new(projects, &{&1.id, &1.name})
    )
  end

  defp open_rule(socket, "new") do
    assign(socket,
      editor: %{type: :rule, id: nil, holders: []},
      draft: %{"name" => "", "kind" => "always", "effect" => "priority", "priority" => "0"}
    )
  end

  defp open_rule(socket, id) do
    case Rules.get_rule(user(socket), id) do
      %{rule: rule, rulesets: held} ->
        draft =
          rule.condition
          |> Condition.to_params()
          |> Map.merge(%{
            "name" => rule.name,
            "effect" => if(rule.off, do: "off", else: "priority"),
            "priority" => to_string(rule.priority || 0)
          })

        assign(socket,
          editor: %{type: :rule, id: rule.id, holders: Enum.map(held, & &1.name)},
          draft: draft
        )

      nil ->
        not_found()
    end
  end

  defp open_ruleset(socket, "new") do
    assign(socket,
      editor: %{type: :ruleset, id: nil, credentials: []},
      draft: %{"name" => "", "rules" => [], "add" => ""}
    )
    |> offer()
  end

  defp open_ruleset(socket, id) do
    case Rules.get_ruleset(user(socket), id) do
      %{ruleset: ruleset, rules: rules, credentials: followers} ->
        socket
        |> assign(
          editor: %{type: :ruleset, id: ruleset.id, credentials: Enum.map(followers, & &1.name)},
          draft: %{"name" => ruleset.name, "rules" => Enum.map(rules, & &1.id), "add" => ""}
        )
        |> offer()

      nil ->
        not_found()
    end
  end

  # An address naming what is not the viewer's is the not-found page, as it is for a template of
  # somebody else's: it says nothing about what exists.
  defp not_found, do: raise(Ecto.NoResultsError, queryable: Forge.Credentials.Rule)

  # The viewer's rules that are not in the draft yet, by name.
  defp offer(socket) do
    in_draft = List.wrap(socket.assigns.draft["rules"])

    assign(socket,
      offered: for(%{rule: rule} <- socket.assigns.rules, rule.id not in in_draft, do: rule)
    )
  end

  # -- events --------------------------------------------------------------------------------

  @impl true
  def handle_event(
        "rule:change",
        %{"rule" => params},
        %{assigns: %{editor: %{type: :rule}}} = socket
      ),
      do: {:noreply, assign(socket, draft: params, errors: %{}, refusal: nil)}

  def handle_event(
        "rule:save",
        %{"rule" => params},
        %{assigns: %{editor: %{type: :rule} = editor}} = socket
      ) do
    user = user(socket)

    result =
      if editor.id,
        do: Rules.update_rule(user, editor.id, params),
        else: Rules.create_rule(user, params)

    case result do
      {:ok, _rule} ->
        {:noreply, push_patch(socket, to: ~p"/users/settings/rules?tab=rules")}

      # `draft: params` is an equivalent mutant in use: a browser sends `phx-change` after each edit,
      # and a form not edited is submitted as the draft already holds it, so the draft is what was
      # typed. Only a test that submits values no change event carried could tell the assign from
      # its absence, which a browser never does, so such a test would defend nothing reachable.
      {:error, errors} when is_map(errors) ->
        {:noreply, assign(socket, draft: params, errors: errors)}

      {:error, :not_found} ->
        {:noreply, push_patch(socket, to: ~p"/users/settings/rules?tab=rules")}
    end
  end

  def handle_event("rule:delete", _params, %{assigns: %{editor: %{type: :rule, id: id}}} = socket)
      when is_binary(id) do
    case Rules.delete_rule(user(socket), id) do
      {:ok, _rule} ->
        {:noreply, push_patch(socket, to: ~p"/users/settings/rules?tab=rules")}

      {:error, {:in_use, names}} ->
        {:noreply, assign(socket, refusal: names)}

      {:error, :not_found} ->
        {:noreply, push_patch(socket, to: ~p"/users/settings/rules?tab=rules")}
    end
  end

  def handle_event(
        "ruleset:change",
        %{"ruleset" => params},
        %{assigns: %{editor: %{type: :ruleset}}} = socket
      ) do
    draft = Map.put_new(params, "rules", [])
    {:noreply, socket |> assign(draft: draft, errors: %{}, refusal: nil) |> offer()}
  end

  def handle_event(
        "ruleset:save",
        %{"ruleset" => params},
        %{assigns: %{editor: %{type: :ruleset} = editor}} = socket
      ) do
    user = user(socket)
    attrs = %{"name" => params["name"], "rules" => List.wrap(params["rules"])}

    result =
      if editor.id,
        do: Rules.update_ruleset(user, editor.id, attrs),
        else: Rules.create_ruleset(user, attrs)

    case result do
      {:ok, _ruleset} ->
        {:noreply, push_patch(socket, to: ~p"/users/settings/rules")}

      # The draft kept here is an equivalent mutant for the same reason as in `rule:save`.
      {:error, errors} when is_map(errors) ->
        {:noreply,
         socket |> assign(draft: Map.put_new(params, "rules", []), errors: errors) |> offer()}

      # One of the rules is no longer the viewer's, or is gone.
      {:error, :not_found} ->
        {:noreply,
         socket
         |> assign(
           draft: Map.put_new(params, "rules", []),
           errors: %{"rules" => "one of these rules is not there any more"}
         )
         |> offer()}
    end
  end

  def handle_event(
        "ruleset:delete",
        _params,
        %{assigns: %{editor: %{type: :ruleset, id: id}}} = socket
      )
      when is_binary(id) do
    case Rules.delete_ruleset(user(socket), id) do
      {:ok, _ruleset} ->
        {:noreply, push_patch(socket, to: ~p"/users/settings/rules")}

      {:error, {:in_use, names}} ->
        {:noreply, assign(socket, refusal: names)}

      {:error, :not_found} ->
        {:noreply, push_patch(socket, to: ~p"/users/settings/rules")}
    end
  end

  # The order and the contents of the draft, changed on the page and stored only by Save. The id is
  # the client's and only ever picks among the draft's own entries.
  def handle_event("ruleset:add", _params, %{assigns: %{editor: %{type: :ruleset}}} = socket) do
    draft = socket.assigns.draft
    id = draft["add"]
    ids = List.wrap(draft["rules"])

    # `Map.has_key?` is an equivalent mutant: the form is drawn only from the ids it knows
    # (`ruleset_form/1`), so an id it does not know is never sent back, and `own_rules/2` refuses
    # it on save whatever the draft held. It is kept so that the draft holds only what is shown.
    if is_binary(id) and Map.has_key?(socket.assigns.rules_by_id, id) and id not in ids do
      {:noreply, socket |> put_rules(ids ++ [id]) |> assign_add("") |> offer()}
    else
      {:noreply, socket}
    end
  end

  def handle_event(
        "ruleset:remove",
        %{"id" => id},
        %{assigns: %{editor: %{type: :ruleset}}} = socket
      ),
      do:
        {:noreply,
         socket |> put_rules(List.delete(List.wrap(socket.assigns.draft["rules"]), id)) |> offer()}

  def handle_event(
        "ruleset:up",
        %{"id" => id},
        %{assigns: %{editor: %{type: :ruleset}}} = socket
      ),
      do:
        {:noreply,
         socket |> put_rules(move(List.wrap(socket.assigns.draft["rules"]), id, -1)) |> offer()}

  def handle_event(
        "ruleset:down",
        %{"id" => id},
        %{assigns: %{editor: %{type: :ruleset}}} = socket
      ),
      do:
        {:noreply,
         socket |> put_rules(move(List.wrap(socket.assigns.draft["rules"]), id, 1)) |> offer()}

  defp put_rules(socket, ids),
    do: assign(socket, draft: Map.put(socket.assigns.draft, "rules", ids))

  defp assign_add(socket, id), do: assign(socket, draft: Map.put(socket.assigns.draft, "add", id))

  # One place up or down, within the list; an id that is not in it changes nothing.
  defp move(ids, id, by) do
    case Enum.find_index(ids, &(&1 == id)) do
      nil ->
        ids

      at when at + by < 0 or at + by >= length(ids) ->
        ids

      at ->
        {entry, rest} = List.pop_at(ids, at)
        List.insert_at(rest, at + by, entry)
    end
  end
end
