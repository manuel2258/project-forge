defmodule ForgeWeb.UserLive.Settings do
  use ForgeWeb, :live_view

  on_mount {ForgeWeb.UserAuth, :require_sudo_mode}

  import ForgeWeb.ProjectAssign, only: [project_assign: 1]

  alias Forge.{Accounts, Credentials, Harness, Operator, Projects}
  alias Forge.Credentials.{Plans, Rules}
  alias Forge.Git.Tokens
  alias ForgeWeb.{Capacity, Format, PushEvents, SignIn, Toast, TokenParams, TokenRows, UsagePanel}
  alias ForgeWeb.Components.Tokens, as: TokenViews

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      section="You"
      flash={@flash}
      current_scope={@current_scope}
      frame={@frame}
      capacity={@capacity}
      title="You"
      subline={subline(@current_scope.user)}
      measure="34rem"
    >
      <section id="you-browser" class="you-section">
        <.eyebrow>This browser</.eyebrow>

        <%!-- The switch is this browser's own subscription, which only the browser knows: the
              hook reads it and sets `aria-checked`, and `phx-update="ignore"` keeps a re-render
              from setting it back. --%>
        <button
          :if={@push_key}
          id="push-switch"
          type="button"
          role="switch"
          aria-checked="false"
          phx-hook="PushSubscribe"
          phx-update="ignore"
          data-vapid-key={@push_key}
          class="you-row you-row--switch"
        >
          <span class="you-row-text">
            <span>Notify me of blocking questions</span>
            <span class="you-row-detail">Push notifications, this browser only</span>
          </span>
          <span class="you-switch" aria-hidden="true"></span>
        </button>
        <.error_note :if={@push_error} id="push-error">{@push_error}</.error_note>

        <div id="you-theme" class="you-row you-row--stack">
          <span id="you-theme-label">Theme</span>
          <%!-- Drawn like `segmented/1`, but the selected look follows `data-theme` on <html>,
                which the browser sets: the server does not know this browser's theme. --%>
          <div class="ui-seg you-theme" role="group" aria-labelledby="you-theme-label">
            <button
              :for={theme <- ~w(system dark light)}
              type="button"
              class="ui-seg-opt"
              phx-click={JS.dispatch("phx:set-theme")}
              data-phx-theme={theme}
            >
              {theme}
            </button>
          </div>
        </div>
      </section>

      <section id="you-account" class="you-section">
        <.eyebrow>Account</.eyebrow>

        <div id="you-signed-in" class="you-row">
          <span class="you-row-quiet">Signed in with</span>
          <span class="you-row-ways">
            <span :for={way <- @ways} class="you-row-value">{way}</span>
          </span>
        </div>

        <.form
          for={@email_form}
          id="email_form"
          phx-submit="update_email"
          phx-change="validate_email"
          class="you-form"
        >
          <.input
            field={@email_form[:email]}
            type="email"
            label="Email"
            autocomplete="username"
            spellcheck="false"
            required
          />
          <.error_note :if={@email_error} id="email-error">{@email_error}</.error_note>
          <.button phx-disable-with="Sending…">Change email</.button>
        </.form>

        <.form
          for={@password_form}
          id="password_form"
          action={~p"/users/update-password"}
          method="post"
          phx-change="validate_password"
          phx-submit="update_password"
          phx-trigger-action={@trigger_submit}
          class="you-form"
        >
          <input
            name={@password_form[:email].name}
            type="hidden"
            id="hidden_user_email"
            spellcheck="false"
            value={@current_email}
          />
          <.input
            field={@password_form[:password]}
            type="password"
            label="New password"
            autocomplete="new-password"
            spellcheck="false"
            required
          />
          <.input
            field={@password_form[:password_confirmation]}
            type="password"
            label="Confirm new password"
            autocomplete="new-password"
            spellcheck="false"
          />
          <.button phx-disable-with="Saving…">Save password</.button>
        </.form>
      </section>

      <.credentials
        credentials={@credentials}
        funds={@funds}
        spent={@spent}
        detail={@detail}
        in_use={@in_use}
        windows={@windows}
        projects={@projects}
        rulesets={@rulesets}
        lines={@lines}
        form={@credential_form}
        seq={@credential_seq}
        error={@credential_error}
        plan_drafts={@plan_drafts}
        plan_errors={@plan_errors}
        add_plan_errors={@add_plan_errors}
      />

      <%!-- The viewer's own tokens, seen by their owner alone — a node admin included
            (`docs/design/ui.md` § You › Tokens, `docs/design/tokens.md`). The form and the band
            are the ones project settings draws; on a phone each takes the section's place. --%>
      <TokenViews.tokens_section
        :if={not @issuing and is_nil(@issued)}
        kind={:person}
        class="you-section"
        rows={@tokens}
        show_spent={@show_spent}
        revoke_error={@revoke_error}
        add_path={~p"/users/settings?issue=token"}
      />

      <section :if={@issuing and is_nil(@issued)} id="you-token-issue" class="you-section">
        <.link patch={~p"/users/settings"} class="settings-back tok-back">‹ Tokens</.link>
        <TokenViews.token_form
          owner={:person}
          form={@token_form}
          nonce={@token_nonce}
          error={@token_error}
          projects={@projects}
          tickets={@offer_tickets}
          class="you-form"
        />
      </section>

      <section :if={@issued} id="you-token-issued" class="you-section">
        <TokenViews.token_issued owner={:person} issued={@issued} />
      </section>

      <%!-- Where to go from here, after what is yours to set (UX pass, D20): they sat between
            "Signed in with" and the email field, which they have nothing to do with. --%>
      <section id="you-elsewhere" class="you-section">
        <.link :if={@waiting} id="you-accounts" navigate={~p"/accounts"} class="you-row">
          <span>Accounts</span>
          <span class={["you-row-value", @waiting > 0 && "you-row-value--waiting"]}>
            {@waiting} waiting ›
          </span>
        </.link>

        <.link id="you-usage" navigate={~p"/usage"} class="you-row">
          <span>Usage</span>
          <span class="you-row-value you-row-quiet">
            5h {Capacity.shown(@capacity["five_hour"])} · week {Capacity.shown(@capacity["seven_day"])} ›
          </span>
        </.link>
      </section>

      <.link id="you-sign-out" href={~p"/users/log-out"} method="delete" class="you-sign-out">
        Sign out
      </.link>
    </Layouts.app>
    """
  end

  defp subline(user), do: if(user.node_admin, do: user.email <> " · admin", else: user.email)

  @impl true
  def mount(%{"token" => token}, _session, socket) do
    case Accounts.update_user_email(socket.assigns.current_scope.user, token) do
      {:ok, _user} ->
        {:ok,
         socket
         |> Toast.put("Email changed successfully.")
         |> push_navigate(to: ~p"/users/settings")}

      # Said under the email field, where a new link is asked for: the address carries it,
      # because the page it lands on is a new one.
      {:error, _} ->
        {:ok, push_navigate(socket, to: ~p"/users/settings?email=expired")}
    end
  end

  def mount(params, _session, socket) do
    user = socket.assigns.current_scope.user
    email_changeset = Accounts.change_user_email(user, %{}, validate_unique: false)
    password_changeset = Accounts.change_user_password(user, %{}, hash_password: false)

    socket =
      socket
      |> assign(:current_email, user.email)
      |> PushEvents.init()
      |> assign(:ways, ways(user))
      |> assign(:waiting, user.node_admin && Forge.Queue.waiting_accounts(user))
      |> assign(:email_form, to_form(email_changeset))
      |> assign(:password_form, to_form(password_changeset))
      |> assign(:trigger_submit, false)
      |> assign(:email_error, email_error(params))
      |> assign(plan_drafts: %{}, plan_errors: %{})
      |> load_credentials()
      |> reset_credential_form()
      |> assign(
        issuing: false,
        # The secret, held only until the person leaves it: never in a flash or the URL.
        issued: nil,
        show_spent: false,
        revoke_error: nil,
        token_form: token_form(),
        token_nonce: token_nonce(),
        token_error: nil
      )
      |> load_tokens()

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket),
    do: {:noreply, assign(socket, issuing: params["issue"] == "token")}

  defp email_error(%{"email" => "expired"}),
    do: "Email change link is invalid or it has expired. Ask for another below."

  defp email_error(_params), do: nil

  # How this account signs in, as the accounts page says it (`SignIn.ways/2`).
  defp ways(user), do: SignIn.ways(user, Accounts.identities_by_user([user])[user.id] || [])

  # -- inference credentials --------------------------------------------------------------------
  #
  # Yours and nobody else's: every call below takes the acting user, and `Forge.Credentials`
  # reads the row scoped to them before it does anything (`docs/design/credentials.md`). This page
  # is behind sudo mode like the rest of it, which is right for the one place a token is typed.
  #
  # **The secret never enters this LiveView's assigns.** `Credentials.list/1` does not load the
  # column, and the form below is assigned from params with the secret dropped — on every change
  # and on a failed submit alike. The input is `phx-update="ignore"` so that re-rendering the form
  # without a value does not wipe what the person typed, and its id carries a sequence so that a
  # successful add replaces it with an empty one.

  # Spend and limits are read with the list, so they are as of the last action on this page rather
  # than live; a revoked credential's spend is still its own, so it is read for those too.
  defp load_credentials(socket) do
    user = socket.assigns.current_scope.user
    credentials = Credentials.list(user)
    ids = Enum.map(credentials, & &1.id)
    funds = Map.new(credentials, &{&1.id, Credentials.projects(&1)})
    spent = Credentials.used_today(ids)
    windows = Credentials.windows(ids)
    projects = Projects.list(user)

    assign(socket,
      credentials: credentials,
      funds: funds,
      spent: spent,
      detail: Credentials.detail_today(ids),
      windows: windows,
      in_use: Credentials.in_use(ids),
      projects: projects,
      # Which ruleset each follows and what that makes its priority now: the owner's alone, read as
      # of this action like the figures beside it (`ui.md` § Account settings).
      rulesets: Rules.list_rulesets(user),
      lines:
        Rules.now_lines(
          user,
          credentials,
          %{
            funds: funds,
            windows: windows,
            spent: spent,
            names: Map.new(projects, &{&1.id, &1.name})
          },
          DateTime.utc_now()
        )
    )
  end

  # -- the viewer's own tokens ------------------------------------------------------------------
  #
  # Every call takes the acting user and reads only theirs (`Tokens.list/1` of a user is by
  # owner, and `Operator.revoke_own_token/2` resolves the id among their own), so a token's id on
  # the wire is never what reaches it. The form and rows are `ForgeWeb.Components.Tokens`'.

  defp token_form, do: to_form(TokenParams.fresh(), as: :token)

  # A second submit of the form this page rendered is a no-op: the nonce is spent by the first.
  defp token_nonce, do: 12 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

  defp load_tokens(socket) do
    user = socket.assigns.current_scope.user

    assign(socket,
      tokens: TokenRows.rows(Tokens.list(user), viewer: user),
      offer_tickets: TokenRows.offerable_tickets(socket.assigns.projects)
    )
  end

  defp reset_credential_form(socket) do
    harness = List.first(Harness.names())
    kind = harness |> Harness.kinds() |> List.first() |> then(&(&1 && elem(&1, 0)))

    socket
    |> assign(:credential_form, credential_form(%{"harness" => harness, "kind" => kind}))
    |> assign(:credential_seq, (socket.assigns[:credential_seq] || 0) + 1)
    |> assign(:credential_error, nil)
    |> assign(:add_plan_errors, %{})
  end

  defp credential_form(params), do: to_form(Map.delete(params, "secret"), as: :credential)

  @impl true
  def handle_event("validate", %{"token" => params}, socket) do
    {:noreply,
     assign(socket, token_form: to_form(TokenParams.draw(params), as: :token), token_error: nil)}
  end

  # The nonce is spent by the first submit; a repeat of the same form is ignored whole.
  def handle_event(
        "issue",
        %{"token" => %{"nonce" => nonce}},
        %{assigns: %{token_nonce: current}} = socket
      )
      when nonce != current,
      do: {:noreply, socket}

  def handle_event("issue", %{"token" => params}, socket) do
    %{current_scope: %{user: user}, projects: projects, offer_tickets: tickets} = socket.assigns
    ctx = %{owner: :person, projects: projects, tickets: tickets}

    with {:ok, opts} <- TokenParams.parse(params, ctx),
         {:ok, secret, token} <- Operator.issue_own_token(user, opts) do
      {:noreply,
       socket
       |> assign(
         issued: %{
           secret: secret,
           token: token,
           default_branch: nil,
           project_names: Map.new(projects, &{&1.id, &1.name}),
           tickets: Map.new(tickets, &{&1.id, %{number: &1.number, project_id: &1.project_id}})
         },
         token_form: token_form(),
         token_nonce: token_nonce(),
         token_error: nil
       )
       |> load_tokens()
       |> push_patch(to: ~p"/users/settings")}
    else
      {:error, reason} ->
        {:noreply,
         assign(socket,
           token_form: to_form(TokenParams.draw(params), as: :token),
           token_error: TokenParams.message(reason)
         )}
    end
  end

  def handle_event("dismiss", _params, socket), do: {:noreply, assign(socket, issued: nil)}

  def handle_event("toggle-spent", _params, socket),
    do: {:noreply, update(socket, :show_spent, &(not &1))}

  # The id is the client's, and `Operator.revoke_own_token/2` answers `:not_found` for one that is
  # not the caller's — which is why this does not distinguish the two.
  def handle_event("revoke", %{"id" => id}, socket) do
    case Operator.revoke_own_token(socket.assigns.current_scope.user, id) do
      {:ok, _token} -> {:noreply, socket |> assign(revoke_error: nil) |> load_tokens()}
      {:error, _reason} -> {:noreply, load_tokens(socket)}
    end
  end

  def handle_event("validate_email", params, socket) do
    %{"user" => user_params} = params

    email_form =
      socket.assigns.current_scope.user
      |> Accounts.change_user_email(user_params, validate_unique: false)
      |> Map.put(:action, :validate)
      |> to_form()

    {:noreply, assign(socket, email_form: email_form)}
  end

  def handle_event("update_email", params, socket) do
    %{"user" => user_params} = params
    user = socket.assigns.current_scope.user
    true = Accounts.sudo_mode?(user)

    case Accounts.change_user_email(user, user_params) do
      %{valid?: true} = changeset ->
        Accounts.deliver_user_update_email_instructions(
          Ecto.Changeset.apply_action!(changeset, :insert),
          user.email,
          &url(~p"/users/settings/confirm-email/#{&1}")
        )

        info = "A link to confirm your email change has been sent to the new address."
        {:noreply, socket |> Toast.put(info)}

      changeset ->
        {:noreply, assign(socket, :email_form, to_form(changeset, action: :insert))}
    end
  end

  def handle_event("validate_password", params, socket) do
    %{"user" => user_params} = params

    password_form =
      socket.assigns.current_scope.user
      |> Accounts.change_user_password(user_params, hash_password: false)
      |> Map.put(:action, :validate)
      |> to_form()

    {:noreply, assign(socket, password_form: password_form)}
  end

  # This browser's push subscription: one head each, so the inventory can read them
  # (`authorization_inventory_test.exs`), all handled by `ForgeWeb.PushEvents`.
  def handle_event("push:subscribe" = event, params, socket), do: push(event, params, socket)
  def handle_event("push:unsubscribe" = event, params, socket), do: push(event, params, socket)
  def handle_event("push:error" = event, params, socket), do: push(event, params, socket)

  # Changing the harness changes the kinds it offers. What arrives is every field of the form,
  # the secret included, and all of it but the secret is kept.
  def handle_event("credential-change", %{"credential" => params}, socket) do
    params =
      case Harness.kinds(params["harness"]) do
        [] -> params
        kinds -> Map.update(params, "kind", nil, &kind_for(&1, kinds))
      end

    {:noreply, assign(socket, :credential_form, credential_form(offered_plan(params)))}
  end

  def handle_event("add-credential", %{"credential" => params}, socket) do
    attrs = %{
      name: params["name"],
      harness: params["harness"],
      kind: params["kind"],
      secret: params["secret"],
      daily_limit: limit(blank(params["daily_limit"])),
      expires_on: blank(params["expires_on"]),
      weight_plan: blank(params["weight_plan"]),
      weight_five_hour: blank(params["weight_five_hour"]),
      weight_weekly: blank(params["weight_weekly"])
    }

    case Credentials.create(socket.assigns.current_scope.user, attrs) do
      {:ok, _credential} ->
        {:noreply, socket |> load_credentials() |> reset_credential_form()}

      {:error, changeset} ->
        {:noreply,
         socket
         |> assign(:credential_form, credential_form(params))
         |> assign(:add_plan_errors, plan_errors(changeset))
         |> assign(:credential_error, errors(changeset))}
    end
  end

  # The id is the client's, and `Credentials` answers `:not_found` for one that is not the
  # caller's — which is why neither of these distinguishes the two.
  def handle_event("check-credential", %{"id" => id}, socket) do
    Credentials.recheck(socket.assigns.current_scope.user, id)
    {:noreply, load_credentials(socket)}
  end

  def handle_event("revoke-credential", %{"id" => id}, socket) do
    Credentials.revoke(socket.assigns.current_scope.user, id)
    {:noreply, load_credentials(socket)}
  end

  # Both reach a project's pool, and both are refused unless the caller owns the credential *and*
  # is a member of that project — `Credentials.assign/3` reads both, whatever ids arrive.
  def handle_event("assign-credential", %{"credential" => id, "project" => project_id}, socket) do
    case Credentials.assign(socket.assigns.current_scope.user, id, project_id) do
      {:ok, _assignment} ->
        {:noreply, socket |> load_credentials() |> assign(:credential_error, nil)}

      {:error, :not_a_member} ->
        {:noreply, assign(socket, :credential_error, "you are not in that project")}

      {:error, _reason} ->
        {:noreply, assign(socket, :credential_error, "could not assign it")}
    end
  end

  # Saved as soon as a ruleset is chosen. The ids are the client's: `Rules.follow/3` answers
  # `:not_found` for a credential or a ruleset that is not the caller's, and the page is read again
  # either way, so what a refused choice leaves on screen is what is stored.
  def handle_event("follow", %{"credential" => id, "ruleset" => ruleset_id}, socket) do
    Rules.follow(socket.assigns.current_scope.user, id, ruleset_id)
    {:noreply, load_credentials(socket)}
  end

  # A plan is saved as soon as one is chosen, as *Follows* is; **Custom is the one that waits**, for
  # its two numbers and a Save. The form's change event is also what the client replays after a
  # reconnect (`ui.md` § A reconnect is not a reload), with whatever the form showed. Custom's is only
  # *kept* — a draft per row — and a replay saves nothing; **a named plan would be saved, over what
  # another tab chose meanwhile**, so the form carries `was`, the plan it was drawn over, and a change
  # is acted on only while that is still the stored plan: otherwise the page is drawn again as it
  # stands. The ids are the client's: `Credentials.set_plan/3` answers `:not_found` for one that is not
  # the caller's, and the page is read again either way, so what a refused choice leaves on screen is
  # what is stored.
  def handle_event("plan", %{"credential" => id} = params, socket) do
    cond do
      not drawn_over_stored?(socket, id, params) ->
        stale_plan(socket, id)

      params["weight_plan"] == "custom" ->
        {:noreply,
         assign(socket,
           plan_drafts: Map.put(socket.assigns.plan_drafts, id, draft(params)),
           plan_errors: Map.delete(socket.assigns.plan_errors, id)
         )}

      true ->
        save_plan(socket, id, params)
    end
  end

  def handle_event("save-plan", %{"credential" => id} = params, socket) do
    if drawn_over_stored?(socket, id, params),
      do: save_plan(socket, id, params),
      else: stale_plan(socket, id)
  end

  def handle_event("unassign-credential", %{"credential" => id, "project" => project_id}, socket) do
    Credentials.unassign(socket.assigns.current_scope.user, id, project_id)
    {:noreply, load_credentials(socket)}
  end

  def handle_event("update_password", params, socket) do
    %{"user" => user_params} = params
    user = socket.assigns.current_scope.user
    true = Accounts.sudo_mode?(user)

    case Accounts.change_user_password(user, user_params) do
      %{valid?: true} = changeset ->
        {:noreply, assign(socket, trigger_submit: true, password_form: to_form(changeset))}

      changeset ->
        {:noreply, assign(socket, password_form: to_form(changeset, action: :insert))}
    end
  end

  # The form was drawn over the plan the credential has now. One that is not the caller's has no plan
  # to compare: `set_plan/3` is what refuses it. (`nil -> true` against `nil -> false` is an
  # **equivalent mutant**: either way nothing is saved for somebody else's credential — `set_plan/3`
  # refuses a named plan or a Save, and a Custom choice only keeps a draft for a row no page draws —
  # and nothing a person can see differs.)
  defp drawn_over_stored?(socket, id, params) do
    case Credentials.get(socket.assigns.current_scope.user, id) do
      %{weight_plan: stored} -> params["was"] == (stored || "")
      nil -> true
    end
  end

  defp stale_plan(socket, id) do
    {:noreply,
     socket
     |> assign(
       plan_drafts: Map.delete(socket.assigns.plan_drafts, id),
       plan_errors: Map.delete(socket.assigns.plan_errors, id)
     )
     |> load_credentials()}
  end

  defp draft(params), do: Map.take(params, ["weight_plan", "weight_five_hour", "weight_weekly"])

  defp save_plan(socket, id, params) do
    attrs = %{
      "weight_plan" => blank(params["weight_plan"]),
      "weight_five_hour" => blank(params["weight_five_hour"]),
      "weight_weekly" => blank(params["weight_weekly"])
    }

    case Credentials.set_plan(socket.assigns.current_scope.user, id, attrs) do
      {:error, %Ecto.Changeset{} = changeset} ->
        # What was typed stays, and the reason is beside the box it is about.
        {:noreply,
         assign(socket,
           plan_drafts: Map.put(socket.assigns.plan_drafts, id, draft(params)),
           plan_errors: Map.put(socket.assigns.plan_errors, id, plan_errors(changeset))
         )}

      _saved_or_not_found ->
        {:noreply,
         socket
         |> assign(
           plan_drafts: Map.delete(socket.assigns.plan_drafts, id),
           plan_errors: Map.delete(socket.assigns.plan_errors, id)
         )
         |> load_credentials()}
    end
  end

  # The reason for each of a plan's three fields, beside the box it is about.
  defp plan_errors(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {message, _opts} -> message end)
    |> Map.take([:weight_plan, :weight_five_hour, :weight_weekly])
    |> Map.new(fn {field, [message | _]} -> {field, message} end)
  end

  # A harness that does not offer the chosen plan (Codex's choice is not set and Custom only) drops it.
  defp offered_plan(params) do
    offered = for plan <- Plans.offered(params["harness"]), do: plan || ""

    if Map.get(params, "weight_plan", "") in offered,
      do: params,
      else: Map.put(params, "weight_plan", "")
  end

  # The kind chosen, while the harness takes it; otherwise that harness's first.
  defp kind_for(kind, kinds) do
    if List.keymember?(kinds, kind, 0), do: kind, else: kinds |> List.first() |> elem(0)
  end

  # What the credential used today, in windows with the weighted tokens counted behind them, and
  # its daily limit in the same unit, which is shown and never enforced. The day is
  # `Forge.Spend.day/1`'s, in UTC. (A Claude API key's dollar figure and the tokens by kind are drawn beside it.)
  defp spend(used, limit) do
    used = used || 0
    windows = Format.windows(used)
    counted = "#{ForgeCore.Usage.format(used)} weighted tokens"
    today = if windows, do: "#{windows} today (#{counted})", else: "#{counted} today"

    case limit do
      nil -> today
      limit -> "#{today} of #{ForgeCore.Usage.format(limit)}/day, not enforced"
    end
  end

  # The tokens counted behind today's figure, by kind, **one group per model class its runs used**
  # (`Credentials.detail_today/2`): a model in no class under its own name, and flagged where the
  # credential's harness is Claude Code (a Codex model is in no class by design), and what no model
  # name accounts for under *model not recorded*, which is not flagged.
  defp token_groups(%{parts: parts}, credential) do
    for %{group: group, tokens: tokens} <- parts, kinds = Format.kinds(tokens) do
      {label, flagged?} =
        case group do
          {:class, class} -> {class, false}
          {:model, name} -> {name, credential.harness == "claude_code"}
          :unrecorded -> {"model not recorded", false}
        end

      %{label: label, kinds: kinds, flagged?: flagged?}
    end
  end

  defp token_groups(_none, _credential), do: []

  # Only a Claude API key is billed in dollars, so only its row carries the figure.
  defp dollars_line(%{kind: "api_key", harness: "claude_code"}, %{
         claude_cost_usd: %Decimal{} = cost
       }),
       do: "Claude Code's figure: $#{Decimal.round(cost, 2)} today"

  defp dollars_line(_credential, _detail), do: nil

  # Five-hour, then the week, then anything else the provider names, as it names it.
  defp ordered(windows) do
    Enum.sort_by(windows, fn {type, _window} ->
      {Enum.find_index(["five_hour", "seven_day"], &(&1 == type)) || 2, type}
    end)
  end

  defp window_line(type, window) do
    figure = if is_number(window.utilization), do: " #{round(window.utilization * 100)}%"
    "#{window_label(type)}#{figure} · resets #{reset(window.resets_at)}"
  end

  defp window_label("five_hour"), do: "5h"
  defp window_label("seven_day"), do: "week"
  defp window_label(type), do: type

  # The time alone within a day, the weekday with it beyond: a weekly reset is days away.
  defp reset(at) do
    if DateTime.diff(at, DateTime.utc_now()) < 86_400,
      do: Calendar.strftime(at, "%H:%M UTC"),
      else: Calendar.strftime(at, "%a %H:%M UTC")
  end

  # A limit typed as `4M` or `800k` is read as `ForgeCore.Usage.parse/1` reads a budget; what does
  # not parse is passed on as typed, so the changeset refuses it as an invalid number.
  defp limit(nil), do: nil

  defp limit(text) do
    case ForgeCore.Usage.parse(text) do
      {:ok, tokens} -> tokens
      {:error, _} -> text
    end
  end

  defp blank(nil), do: nil
  defp blank(value), do: if(String.trim(value) == "", do: nil, else: String.trim(value))

  # Field and message only. A changeset's values are never rendered: the one that matters here is
  # sealed, and an error that quoted its field's value is how a secret reaches a page.
  defp errors(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {message, _opts} -> message end)
    |> Map.drop([:weight_plan, :weight_five_hour, :weight_weekly])
    |> Enum.map_join("; ", fn {field, messages} -> "#{field} #{Enum.join(messages, ", ")}" end)
    |> case do
      "" -> nil
      sentence -> sentence
    end
  end

  attr :credentials, :list, required: true
  attr :funds, :map, required: true
  attr :spent, :map, required: true
  attr :detail, :map, default: %{}
  attr :windows, :map, required: true
  attr :in_use, :any, required: true
  attr :projects, :list, required: true
  attr :rulesets, :list, default: []
  attr :lines, :map, default: %{}
  attr :form, :any, required: true
  attr :seq, :integer, required: true
  attr :error, :string, default: nil
  attr :plan_drafts, :map, default: %{}
  attr :plan_errors, :map, default: %{}
  attr :add_plan_errors, :map, default: %{}

  defp credentials(assigns) do
    ~H"""
    <section id="credentials" class="you-section">
      <.eyebrow>Inference credentials</.eyebrow>
      <p class="you-lede">
        The tokens your agents authenticate with. Yours and nobody else's: a job spends one only
        when you have assigned it to that job's project, and a project with several picks between
        them per job. Each is tried against the provider when you add it — a Codex credential only
        for its shape, its first job being the check — and the token is never shown again.
      </p>
      <p id="credentials-picks" class="you-lede">
        A pool tries the lowest priority first, and among credentials of the same priority the one
        that has used least today for its size, a credential's size being its plan's five-hour
        weight (1 when no plan is set). A credential's priority now comes from the ruleset it
        follows; with none it is 0.
      </p>

      <%!-- Rows separated by a rule, not boxed: a row is not something to tap, and § The
            affordance rule reserves the border for what is. --%>
      <ul class="you-credentials">
        <li
          :for={credential <- @credentials}
          id={"credential-#{credential.id}"}
          class={["you-credential", Credentials.revoked?(credential) && "you-credential--revoked"]}
        >
          <div class="you-credential-head">
            <%!-- Cut to the row, whole in its title, as names are everywhere else (`ui.md`): the
                  name is the owner's and as long as they typed. --%>
            <span class="you-credential-name" title={credential.name}>{credential.name}</span>
            <span class="you-credential-fact">
              {Harness.label(credential.harness)} · {Harness.kind_label(
                credential.harness,
                credential.kind
              )}
            </span>
          </div>
          <p class="you-credential-fact">{status(credential)}</p>
          <p
            :if={detail(credential, @in_use)}
            class={["you-credential-fact", expiring?(credential) && "text-warning"]}
          >
            {detail(credential, @in_use)}
          </p>
          <p class="you-credential-fact" title={Format.exact(Map.get(@spent, credential.id))}>
            {spend(Map.get(@spent, credential.id), credential.daily_limit)}
          </p>
          <%!-- One line per model class the credential's runs used today, a model in no class under
                its own name, cut to the row and whole in its title like every name (`ui.md`). --%>
          <div
            :if={token_groups(Map.get(@detail, credential.id), credential) != []}
            id={"credential-#{credential.id}-tokens"}
            class="you-credential-groups"
          >
            <div
              :for={group <- token_groups(Map.get(@detail, credential.id), credential)}
              class="you-credential-group"
            >
              <p class="you-credential-fact you-credential-group-line">
                <span class="you-credential-group-name">
                  <span class="you-credential-group-label" title={group.label}>{group.label}</span>:
                </span>
                <span class="you-credential-group-kinds">{group.kinds}</span>
              </p>
              <p :if={group.flagged?} class="you-credential-fact text-warning">
                in no model class: counted at the common weights
              </p>
            </div>
          </div>
          <%!-- Claude Code's own dollar figure, for the one kind billed in dollars; read by no
                cap. --%>
          <p
            :if={dollars_line(credential, Map.get(@detail, credential.id))}
            id={"credential-#{credential.id}-dollars"}
            class="you-credential-fact"
          >
            {dollars_line(credential, Map.get(@detail, credential.id))}
          </p>
          <%!-- One line per window the provider has reported, drawn by capacity.md's rules: a
                figure only when one was given, the reset always, warning colour only while it
                blocks — when the line is also drawn full, because a limited credential counts as
                full. --%>
          <div
            :for={{type, window} <- ordered(Map.get(@windows, credential.id, %{}))}
            id={"credential-#{credential.id}-#{type}"}
            class={["you-window", window.limited && "text-warning"]}
          >
            <.usage_line
              :if={line(type)}
              window={line(type)}
              percent={UsagePanel.own_percent(window)}
            />
            <span class="you-window-text">
              {window_line(type, window)}{if window.limited, do: " · rate-limited"}
            </span>
          </div>
          <.plan
            :if={not Credentials.revoked?(credential)}
            credential={credential}
            draft={Map.get(@plan_drafts, credential.id)}
            errors={Map.get(@plan_errors, credential.id, %{})}
          />
          <.follows
            :if={not Credentials.revoked?(credential)}
            credential={credential}
            rulesets={@rulesets}
            line={Map.get(@lines, credential.id)}
          />
          <div :if={not Credentials.revoked?(credential)} class="you-credential-actions">
            <.button
              :if={not checked_by_shape?(credential)}
              size="sm"
              phx-click="check-credential"
              phx-value-id={credential.id}
            >
              Check again
            </.button>
            <.confirm
              id={"revoke-credential-#{credential.id}"}
              label="Revoke"
              act="Revoke it"
              sentence={"Revoke #{credential.name}? No job will start on it again, and the token is deleted."}
              class="ui-confirm--inline"
              phx-click="revoke-credential"
              phx-value-id={credential.id}
            />
          </div>
          <.funds
            :if={not Credentials.revoked?(credential)}
            credential={credential}
            assigned={Map.get(@funds, credential.id, [])}
            projects={@projects}
          />
        </li>
        <li :if={@credentials == []} class="you-lede">
          None yet, so none of your projects can run a job on your account.
        </li>
      </ul>

      <.link id="credential-rules-link" navigate={~p"/users/settings/rules"} class="you-row">
        <span>Rules and rulesets</span>
        <span class="you-row-value">›</span>
      </.link>

      <.error_note :if={@error} class="you-error">{@error}</.error_note>

      <.form
        for={@form}
        id="credential-form"
        phx-change="credential-change"
        phx-submit="add-credential"
        class="you-form"
      >
        <h2 class="you-form-title">Add a credential</h2>
        <.input field={@form[:name]} type="text" label="Name" autocomplete="off" />
        <.input
          field={@form[:harness]}
          type="select"
          label="Harness"
          options={for h <- Harness.names(), do: {Harness.label(h), h}}
        />
        <.input
          field={@form[:kind]}
          type="select"
          label="Kind"
          options={for {kind, label} <- Harness.kinds(@form.params["harness"]), do: {label, kind}}
        />
        <p
          :if={@form.params["kind"] == "chatgpt_login"}
          id="login-howto"
          class="you-howto"
        >
          Make one for forge alone: <code>CODEX_HOME=$(mktemp -d) codex login --device-auth</code>,
          then paste that folder's <code>auth.json</code>. It must be a login made
          for forge alone: Codex renews a login by itself, and a copy that something else renewed
          first stops working. A job that takes it can keep using the account until you sign that
          login out at OpenAI; revoking it here only stops forge using it.
        </p>
        <p
          :if={@form.params["kind"] == "access_token"}
          id="token-howto"
          class="you-howto"
        >
          Created in your workspace's settings by an admin of the workspace: a fixed token with an
          expiry its creator chose.
        </p>
        <%!-- Written out rather than `<.input>`, which renders the field's value into the page:
              this one never has a value on the server to render, and must not grow one. A login
              is pasted into a box of several lines, so that a phone can add one. **The kind is in
              the id**: an ignored element is never patched, so the box for another kind has to be
              another element. --%>
        <div
          class="ui-field"
          id={"credential-secret-#{@seq}-#{@form.params["kind"]}"}
          phx-update="ignore"
        >
          <label for={"credential-secret-input-#{@seq}"} class="ui-field-label">
            {if @form.params["kind"] == "chatgpt_login", do: "Login (auth.json)", else: "Token"}
          </label>
          <textarea
            :if={@form.params["kind"] == "chatgpt_login"}
            name="credential[secret]"
            id={"credential-secret-input-#{@seq}"}
            rows="6"
            autocomplete="off"
            spellcheck="false"
            class="ui-field-input you-login-box"
          ></textarea>
          <input
            :if={@form.params["kind"] != "chatgpt_login"}
            type="password"
            name="credential[secret]"
            id={"credential-secret-input-#{@seq}"}
            autocomplete="off"
            class="ui-field-input"
          />
        </div>
        <.input
          field={@form[:weight_plan]}
          type="select"
          label="Plan (optional)"
          options={
            for plan <- Plans.offered(@form.params["harness"]), do: {Plans.label(plan), plan || ""}
          }
        />
        <.custom_weights
          :if={@form.params["weight_plan"] == "custom"}
          prefix="credential"
          values={@form.params}
          errors={@add_plan_errors}
        />
        <.input
          :if={@form.params["kind"] == "access_token"}
          field={@form[:expires_on]}
          type="date"
          label="Expires on (optional: warned about, never enforced)"
        />
        <.input
          field={@form[:daily_limit]}
          type="text"
          label="Daily limit, weighted tokens (optional, not enforced)"
          placeholder="4M"
          autocomplete="off"
        />
        <.button variant="primary" size="xl" phx-disable-with="Checking…">Add it</.button>
      </.form>
    </section>
    """
  end

  # The two windows the frame draws get its line; any other the provider names is text alone.
  defp line("five_hour"), do: "5h"
  defp line("seven_day"), do: "week"
  defp line(_type), do: nil

  attr :credential, :map, required: true
  attr :draft, :map, default: nil, doc: "what was chosen and typed and is not saved"
  attr :errors, :map, default: %{}

  # The credential's plan (ticket 116, `credentials.md` § A credential's plan): saved as soon as a
  # plan is chosen, like Follows beneath it, except Custom, which takes two numbers and a Save. What
  # the row counts as, against Pro, is said under it. A form with an id and a `phx-change`, so what is
  # typed comes back after a reconnect, and `was`, the plan it is drawn over, so that a replay of it
  # cannot save a choice over what another tab has chosen since.
  defp plan(assigns) do
    stored = Map.take(assigns.credential, [:weight_plan, :weight_five_hour, :weight_weekly])

    assigns =
      assign(assigns,
        shown: (assigns.draft && assigns.draft["weight_plan"]) || stored.weight_plan,
        values:
          assigns.draft ||
            %{
              "weight_five_hour" =>
                stored.weight_five_hour && Plans.format(stored.weight_five_hour),
              "weight_weekly" => stored.weight_weekly && Plans.format(stored.weight_weekly)
            }
      )

    ~H"""
    <div class="you-plan">
      <form
        id={"plan-#{@credential.id}"}
        phx-change="plan"
        phx-submit="save-plan"
        class="project-assign-form you-plan-form"
      >
        <input type="hidden" name="credential" value={@credential.id} />
        <input type="hidden" name="was" value={@credential.weight_plan || ""} />
        <label for={"plan-select-#{@credential.id}"} class="project-assign-label">Plan</label>
        <select
          id={"plan-select-#{@credential.id}"}
          name="weight_plan"
          class="machine-select project-assign-select h-[46px]"
        >
          <option
            :for={plan <- Plans.offered(@credential.harness)}
            value={plan || ""}
            selected={plan == @shown or (is_nil(plan) and @shown in [nil, ""])}
          >
            {Plans.label(plan)}
          </option>
        </select>
        <.error_note :if={@errors[:weight_plan]} id={"plan-error-#{@credential.id}"}>
          {@errors[:weight_plan]}
        </.error_note>
        <.custom_weights
          :if={@shown == "custom"}
          prefix={@credential.id}
          values={@values}
          errors={@errors}
          save
        />
      </form>
      <p id={"credential-#{@credential.id}-counts"} class="you-credential-fact">
        {Plans.counts_text(@credential)}
      </p>
    </div>
    """
  end

  attr :prefix, :string, required: true, doc: "makes the boxes' ids its own"
  attr :values, :map, required: true
  attr :errors, :map, default: %{}
  attr :save, :boolean, default: false

  # Custom's two numbers, as multiples of Pro. On a row they are the form's own and a Save beneath;
  # on the add form they are part of it and "Add it" saves. A refused number says why beside its box.
  defp custom_weights(assigns) do
    ~H"""
    <div class="you-plan-custom">
      <div class="you-plan-boxes">
        <div
          :for={{name, label} <- [{"weight_five_hour", "5h ×"}, {"weight_weekly", "week ×"}]}
          class="ui-field"
        >
          <label for={"#{@prefix}-#{name}"} class="ui-field-label">{label}</label>
          <input
            type="number"
            id={"#{@prefix}-#{name}"}
            name={if @save, do: name, else: "credential[#{name}]"}
            value={@values[name]}
            step="0.01"
            min="0"
            max="100"
            inputmode="decimal"
            autocomplete="off"
            class="ui-field-input"
            aria-invalid={@errors[String.to_existing_atom(name)] && "true"}
          />
          <.error_note :if={@errors[String.to_existing_atom(name)]} id={"#{@prefix}-#{name}-error"}>
            {@errors[String.to_existing_atom(name)]}
          </.error_note>
        </div>
      </div>
      <.button :if={@save} size="sm" type="submit">Save</.button>
      <p class="you-credential-fact">
        Weights are multiples of Pro. Forge's plans may change and are updated by hand.
      </p>
    </div>
    """
  end

  attr :credential, :map, required: true
  attr :rulesets, :list, required: true
  attr :line, :map, default: nil

  # The ruleset this credential follows, and what that makes its priority now. With nothing to
  # follow the row says so in plain text, since a select with one empty option is a control that
  # does nothing. The select saves on change: no button (`ui.md` § Account settings).
  defp follows(assigns) do
    ~H"""
    <div class="you-follows">
      <form
        :if={@rulesets != []}
        id={"follows-#{@credential.id}"}
        phx-change="follow"
        class="project-assign-form"
      >
        <input type="hidden" name="credential" value={@credential.id} />
        <label for={"follows-select-#{@credential.id}"} class="project-assign-label">Follows</label>
        <select
          id={"follows-select-#{@credential.id}"}
          name="ruleset"
          class="machine-select project-assign-select h-[46px]"
        >
          <option value="" selected={is_nil(@credential.ruleset_id)}>no ruleset (priority 0)</option>
          <option
            :for={%{ruleset: ruleset} <- @rulesets}
            value={ruleset.id}
            selected={@credential.ruleset_id == ruleset.id}
          >
            {ruleset.name}
          </option>
        </select>
      </form>
      <p :if={@rulesets == []} id={"follows-none-#{@credential.id}"} class="you-credential-fact">
        no ruleset · priority 0
      </p>
      <p
        :if={@line}
        id={"credential-#{@credential.id}-now"}
        class={["you-credential-fact", @line.off? && "text-warning"]}
      >
        {@line.text}
      </p>
    </div>
    """
  end

  attr :credential, :map, required: true
  attr :assigned, :list, required: true
  attr :projects, :list, required: true

  # Which projects' jobs this credential may pay for. A project with none cannot run a job at all
  # (`docs/design/credentials.md` § How a job picks), so a credential funding nothing says so.
  defp funds(assigns) do
    ~H"""
    <.project_assign
      id={"funds-#{@credential.id}"}
      assigned={@assigned}
      projects={@projects}
      assign="assign-credential"
      unassign="unassign-credential"
      values={[{"credential", @credential.id}]}
      remove="Stop funding"
      label="Funds"
      none="no project yet"
    />
    """
  end

  defp status(credential) do
    cond do
      Credentials.revoked?(credential) -> "revoked"
      credential.check_error -> "not checked: #{credential.check_error}"
      checked_by_shape?(credential) -> "not checked with OpenAI: the first job is the check"
      # No list is not no models: the provider did not say (UX pass, D20).
      (credential.models || []) == [] -> "models not listed"
      true -> Format.counted(length(credential.models), "model")
    end
  end

  # A Codex credential is checked by its shape alone, so there is nothing to check again and nothing
  # the provider said (`docs/design/credentials.md` § Checked on save).
  defp checked_by_shape?(credential),
    do: Forge.Harness.traits(credential.harness, credential.kind).checked == :shape

  # What this kind of credential says of itself, as much as there is: a login's account and plan,
  # when Codex last renewed it, and whether a job holds it now; a token's expiry.
  defp detail(%{kind: "chatgpt_login"} = credential, in_use) do
    [
      credential.account_id && "account #{credential.account_id}",
      credential.plan && "#{credential.plan} plan",
      credential.renewed_at && "renewed #{Calendar.strftime(credential.renewed_at, "%Y-%m-%d")}",
      if(MapSet.member?(in_use, credential.id), do: "in use", else: "free")
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" · ")
  end

  defp detail(%{kind: "access_token", expires_on: %Date{} = on}, _in_use) do
    case Date.diff(on, Date.utc_today()) do
      days when days < 0 -> "expired"
      0 -> "expires today"
      1 -> "1 day left"
      days -> "#{days} days left"
    end
  end

  defp detail(_credential, _in_use), do: nil

  # In the last seven days, and after: the only warning there is, since nothing is enforced.
  defp expiring?(%{kind: "access_token", expires_on: %Date{} = on}),
    do: Date.diff(on, Date.utc_today()) <= 7

  defp expiring?(_credential), do: false

  defp push(event, params, socket), do: {:noreply, PushEvents.handle(event, params, socket)}
end
