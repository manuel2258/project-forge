defmodule ForgeWeb.Components.Tokens do
  @moduledoc """
  The token form, its rows and the band that shows a secret once — **one set of components for
  both pages**, project settings (a project's tokens) and You (the viewer's own), so that the two
  cannot come to say different things (`docs/design/ui.md` § Project settings › Tokens,
  `docs/design/tokens.md`).

  The pages own what is theirs: the events (`validate`, `issue`, `revoke`, `toggle-spent`,
  `dismiss`), the nonce that makes a second submit of the same form a no-op, and what is passed
  here. The words are `ForgeWeb.TokenWords`', the reading of a submitted form is
  `ForgeWeb.TokenParams`', and what a row needs from the database is `ForgeWeb.TokenRows`'.

  Everything a person typed — a token's name above all — is drawn as text.
  """

  use ForgeWeb, :html

  import ForgeWeb.Operator.Components, only: [breakable: 1, copyable: 1, shown_once: 1]

  alias Forge.Git.{Tokens, Url}
  alias Forge.Projects.Project
  alias Forge.Tokens.Areas
  alias ForgeWeb.{TokenParams, TokenWords}

  ## The list

  attr :kind, :atom, required: true, values: [:person, :project]
  attr :rows, :list, required: true, doc: "`ForgeWeb.TokenRows.rows/3`"
  attr :show_spent, :boolean, default: false
  attr :revoke_error, :string, default: nil
  attr :add_path, :string, required: true
  attr :class, :any, default: nil

  @doc "The section: a heading with its count, the rows, the fold of spent ones and Issue."
  def tokens_section(assigns) do
    assigns =
      assign(assigns,
        live_count: Enum.count(assigns.rows, & &1.live),
        spent_count: Enum.count(assigns.rows, &(not &1.live))
      )

    ~H"""
    <section id="tokens-section" aria-labelledby="tokens-heading" class={@class}>
      <div :if={@kind == :project} class="settings-heading">
        <h2 id="tokens-heading">Tokens</h2>
        <span class="settings-count">{@live_count} live</span>
      </div>
      <div :if={@kind == :person} class="tok-heading">
        <.eyebrow id="tokens-heading">Tokens</.eyebrow>
        <span class="settings-count">{@live_count} live</span>
      </div>

      <p :if={@rows == [] and @kind == :project} class="settings-note">
        A token lets an outside program — a script, a dashboard, <code>curl</code>
        — read this project's tickets and their documents, push to git, or both. It is shown once
        when issued; after that a row says what it may do and when it was last used, never what it
        is.
      </p>
      <p :if={@rows == [] and @kind == :person} class="you-lede">
        A token lets a script, a CI job or an agent act as you in the projects you choose, and
        only in the areas you give it. It is shown once when issued; after that a row says what
        it may do and when it was last used, never what it is.
      </p>

      <.error_note :if={@revoke_error} class="settings-error">{@revoke_error}</.error_note>

      <ul :if={@rows != []} id="tokens" class="tok-list">
        <li
          :for={row <- @rows}
          :if={@show_spent or row.live}
          id={"token-#{row.token.id}"}
          class={["tok-row", not row.live && "settings-spent"]}
        >
          <div class="settings-name-line">
            <span class="settings-name">{row.name}</span>
            <span class={["tok-expiry", row.warn && "settings-warning"]}>{row.expiry}</span>
          </div>
          <p class="tok-fact tok-reach">
            <span class="tok-key">Reach</span> {row.reach}
          </p>
          <p class="tok-fact tok-capability">{row.capability}</p>
          <p class="tok-fact settings-sub">
            {row.last_used}<span :if={row.issuer}> · {row.issuer}</span>
          </p>
          <div class="tok-act">
            <.confirm
              :if={row.live and not row.held_by_job}
              id={"revoke-#{row.token.id}"}
              label="Revoke"
              act="Revoke it"
              sentence="Revoke this token? Anything using it stops working."
              phx-click="revoke"
              phx-value-id={row.token.id}
              phx-disable-with="Revoking…"
            />
            <span :if={row.live and row.held_by_job} class="settings-sub">
              held by a job · revoked when it ends
            </span>
          </div>
        </li>
      </ul>

      <.button
        :if={@spent_count > 0}
        type="button"
        variant="quiet"
        size="sm"
        phx-click="toggle-spent"
        class="settings-toggle"
      >
        {if @show_spent,
          do: "Hide expired and revoked",
          else: "Show expired and revoked · #{@spent_count}"}
      </.button>

      <.button
        variant="outline"
        size="lg"
        patch={@add_path}
        class={["settings-add", @kind == :project && "settings-phone"]}
      >
        + Issue a token
      </.button>
    </section>
    """
  end

  ## The form

  attr :owner, :atom, required: true, values: [:person, :project]

  attr :form, :any,
    required: true,
    doc: "a `to_form/2` of `ForgeWeb.TokenParams.draw/1`, `as: :token`"

  attr :nonce, :string, required: true
  attr :error, :string, default: nil
  attr :projects, :list, default: [], doc: "a person's: the projects they may choose"
  attr :tickets, :list, default: [], doc: "the open tickets a *one ticket's branch* may name"
  attr :project, :any, default: nil, doc: "a project's: whose tokens these are"
  attr :class, :any, default: "settings-form"

  @doc """
  The one form. A fresh one grants nothing. `id="token-form"` with `phx-change` is what lets a
  reconnect replay a half-filled form (`docs/design/ui.md` § A reconnect is not a reload).
  """
  def token_form(assigns) do
    p = TokenParams.draw(assigns.form.params)
    person? = assigns.owner == :person

    assigns =
      assign(assigns,
        p: p,
        every?: person? and p["reach"] == "every_project",
        git_choices:
          TokenWords.git_choices(assigns.project && assigns.project.default_branch, person?),
        ticket_options: ticket_options(assigns, p),
        never: never_words(assigns.owner)
      )

    ~H"""
    <section id="issue" aria-labelledby="issue-heading">
      <h2 id="issue-heading" class="settings-form-title">Issue a token</h2>
      <p :if={@owner == :project} class="settings-note">
        For <span class="settings-mono">{breakable(Url.for(@project))}</span>. The username is
        ignored; the token is the password.
      </p>
      <p :if={@owner == :person} class="settings-note">
        A token acts as you, never as more than you are. Choose what it reaches and what it may
        do; nothing is chosen for you.
      </p>

      <.form for={@form} id="token-form" phx-change="validate" phx-submit="issue" class={@class}>
        <input type="hidden" name="token[nonce]" value={@nonce} />

        <.input field={@form[:name]} type="text" label="Name" maxlength="60" mono />

        <fieldset
          :if={@owner == :person}
          id="token-reach-field"
          class="settings-fieldset settings-span"
        >
          <legend class="settings-legend">It reaches</legend>
          <.segmented
            id="token-reach"
            name="token[reach]"
            value={@p["reach"]}
            options={[{"every project", "every_project"}, {"chosen projects", "projects"}]}
          />
          <p :if={@every?} class="tok-hint">
            Every project you are in, including those you join later.
          </p>
          <div :if={@p["reach"] == "projects"} id="token-projects" class="tok-projects">
            <.choice_row
              :for={project <- @projects}
              id={"token-project-#{project.id}"}
              name="token[projects][]"
              value={project.id}
              label={project.name}
              multi
              selected={project.id in @p["projects"]}
            />
            <p :if={@projects == []} class="settings-warning">You are not in a project yet.</p>
          </div>
        </fieldset>

        <fieldset id="token-areas" class="settings-fieldset settings-span">
          <legend class="settings-legend">API: it may</legend>
          <div :for={area <- Areas.areas()} id={"token-area-#{area}"} class="tok-area">
            <div class="tok-area-text">
              <span class="tok-area-name">{Areas.label(area)}</span>
              <span class="tok-hint">{TokenWords.area_hint(area)}</span>
            </div>
            <.segmented
              id={"token-area-#{area}-level"}
              name={"token[areas][#{area}]"}
              size="md"
              value={@p["areas"][to_string(area)]}
              options={levels(area)}
            />
          </div>
        </fieldset>

        <.input
          :if={@every?}
          field={@form[:register]}
          type="checkbox"
          label="It may register projects"
        />

        <fieldset class="settings-fieldset settings-span">
          <legend class="settings-legend">Git: it may</legend>
          <.choice_row
            :for={{value, words, detail} <- @git_choices}
            id={"token-git-#{value}"}
            name="token[git]"
            value={value}
            label={words}
            detail={@p["git"] == value && detail}
            selected={@p["git"] == value}
          />
        </fieldset>

        <.input
          :if={@p["git"] == "branch"}
          field={@form[:ticket]}
          type="select"
          label="Ticket"
          prompt="choose one"
          options={@ticket_options}
        />

        <p :if={@p["git"] == "branch" and @ticket_options == []} class="settings-warning">
          There is no open ticket to write the branch of.
        </p>

        <fieldset class="settings-fieldset">
          <legend class="settings-legend">It expires</legend>
          <.segmented
            id="token-expiry"
            name="token[expiry]"
            value={@p["expiry"]}
            options={[{"after days", "days"}, {"never", "never"}]}
          />
          <.stepper
            :if={@p["expiry"] != "never"}
            id="token-days"
            name="token[days]"
            value={@p["days"]}
            min={1}
            max={Tokens.max_days()}
            label="Days it lasts"
          />
          <p :if={@p["expiry"] == "never"} id="token-never" class="settings-warning">{@never}</p>
        </fieldset>

        <.error_note :if={@error} id="token-error" class="settings-error settings-span">
          {@error}
        </.error_note>

        <.button
          type="submit"
          variant="primary"
          size="xl"
          fill
          phx-disable-with="Issuing…"
          class="settings-span"
        >
          Issue it
        </.button>
      </.form>
    </section>
    """
  end

  defp never_words(:project),
    do: "It works until someone revokes it, and outlives whoever issued it."

  defp never_words(:person), do: "It works until you revoke it."

  defp levels(:decisions), do: [{"none", "none"}, {"write", "write"}]
  defp levels(_area), do: [{"none", "none"}, {"read", "read"}, {"write", "write"}]

  # The open tickets the form may name, in the projects the token would reach: all of the viewer's
  # when it reaches every project, the chosen ones when it does not.
  defp ticket_options(%{owner: :person, tickets: tickets}, %{"reach" => "projects"} = p) do
    tickets
    |> Enum.filter(&(&1.project_id in p["projects"]))
    |> Enum.map(&ticket_option(&1, true))
  end

  defp ticket_options(%{owner: owner, tickets: tickets}, _p),
    do: Enum.map(tickets, &ticket_option(&1, owner == :person))

  defp ticket_option(ticket, with_project?) do
    where = if with_project?, do: " · #{ticket.project_name}", else: ""
    {"##{ticket.number} #{ticket.title}#{where}", ticket.id}
  end

  ## The band

  attr :owner, :atom, required: true, values: [:person, :project]
  attr :issued, :map, required: true, doc: "`%{secret: s, token: token}`"

  @doc """
  The one moment the secret exists on screen — never in a flash, a toast or the URL. The `curl`
  line and the MCP connect command only when any area is on, the clone URL only when git is not
  nothing; on You the URL is a pattern with `PROJECT` in it, because a person's token reaches
  several projects.
  """
  def token_issued(assigns) do
    %{token: token, secret: secret} = assigns.issued
    api? = not Areas.empty?(token.areas) or token.register_projects

    assigns =
      assign(assigns,
        token: token,
        secret: secret,
        api?: api?,
        git?: token.git_access != :none,
        url: clone_url(assigns.owner, assigns.issued, secret),
        capability: TokenWords.capability(token, issued_ctx(assigns))
      )

    ~H"""
    <section id="issued" aria-labelledby="issued-heading">
      <.eyebrow>Token issued</.eyebrow>
      <h2 id="issued-heading" class="settings-form-title">{@token.name}</h2>
      <.shown_once id="issued-once" done="dismiss">
        <:note>{@capability}, {ends(@token)}.</:note>
        <.copyable id="issued-secret" value={@secret} label="Token" />
        <.copyable
          :if={@api?}
          id="issued-curl"
          value={"curl -H \"Authorization: Bearer #{@secret}\" #{ForgeWeb.Endpoint.url()}/api/v1/tickets"}
          label="Use it on the API"
        />
        <%!-- The MCP endpoint takes the same bearer as the API, so it is offered where the curl
              line is, and here, the one moment the secret is on screen
              (`docs/design/ui.md` § Project settings › Tokens). --%>
        <.copyable
          :if={@api?}
          id="issued-mcp"
          value={"claude mcp add --transport http forge #{ForgeWeb.Endpoint.url()}/mcp --header \"Authorization: Bearer #{@secret}\""}
          label="Connect an agent over MCP"
        />
        <.copyable :if={@git?} id="issued-url" value={@url} label="Clone URL, token included" />
        <p :if={@git? and @owner == :person} id="issued-url-note" class="settings-note">
          Put the name of the project in place of <code>PROJECT</code>.
        </p>
      </.shown_once>
    </section>
    """
  end

  # A just-issued token has no preloads: its branch's words need its ticket's number, which the
  # issuing page puts in `issued.tickets`.
  defp issued_ctx(%{issued: issued, owner: owner}) do
    %{
      tickets: Map.get(issued, :tickets, %{}),
      default_branch: Map.get(issued, :default_branch),
      project_names: Map.get(issued, :project_names, %{}),
      show_project: owner == :person
    }
  end

  defp clone_url(:project, %{url: url}, _secret) when is_binary(url), do: url
  defp clone_url(_owner, _issued, secret), do: Url.with_token(%Project{name: "PROJECT"}, secret)

  defp ends(%{expires_at: nil}), do: "and it never expires"
  defp ends(%{expires_at: at}), do: "until " <> Calendar.strftime(at, "%-d %b %Y")
end
