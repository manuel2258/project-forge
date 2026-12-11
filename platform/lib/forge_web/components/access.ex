defmodule ForgeWeb.Components.Access do
  @moduledoc """
  What a job or conversation reaches in forge and what it has asked for, drawn once for the four
  places that say it (`docs/design/ui.md` § Access): the queue's item, Talk's card, the job page's
  Access section and a chat's details.

  - `request/1` is a request's own words: the agent's reason, **as text and never markup**, clamped
    to four lines on a phone with *more*, and *What it asks for* in the token list's words.
  - `section/1` is the Access section: what the job holds, who granted it and how, a request
    waiting, and the buttons each person is offered (`Grant access`, `Change it` for every member;
    `Withdraw` only for the granter and a project's admins).

  Every value a job or a person typed is text through the template. Pure: nothing is read here.
  """

  use Phoenix.Component

  import ForgeWeb.CoreComponents, only: [button: 1]
  import ForgeWeb.UI.Data, only: [eyebrow: 1]
  import ForgeWeb.UI.Decisions, only: [confirm: 1]
  import ForgeWeb.UI.Feedback, only: [error_note: 1]

  alias Forge.Grants.Grant
  alias ForgeWeb.{AccessWords, Format, QueuePast}

  attr :id, :string, required: true, doc: "the prefix of the ids drawn here"
  attr :request, :any, required: true, doc: "a `Forge.Grants.Request`"
  attr :project, :string, required: true, doc: "the job's own project's name"
  attr :grant, :any, default: nil, doc: "the grant in force, for the line on what it holds now"

  attr :reason, :boolean,
    default: true,
    doc: "draw the agent's reason (a page that has said it already leaves it out)"

  def request(assigns) do
    assigns = assign(assigns, asked: AccessWords.asked(assigns.request))

    ~H"""
    <div id={@id} class="access-card">
      <div :if={@reason} class="queue-block">
        <.eyebrow>Why, in the agent's words</.eyebrow>
        <QueuePast.clamped id={"#{@id}-reason"} text={@request.reason} />
      </div>
      <div class="queue-block">
        <.eyebrow>What it asks for</.eyebrow>
        <p id={"#{@id}-asks"} class="access-note">{AccessWords.asked_line(@request)}</p>
        <p :if={@request.reach == :tickets} id={"#{@id}-tickets"} class="access-note">
          It named tickets, which a grant cannot be limited to: {Enum.map_join(
            @request.tickets,
            ", ",
            &AccessWords.ticket_words/1
          )}.
        </p>
        <p id={"#{@id}-holds"} class="access-note">{AccessWords.holds(@project, @grant)}</p>
      </div>
    </div>
    """
  end

  attr :id, :string, default: "job-access"
  attr :job, :any, required: true
  attr :project, :string, required: true, doc: "the job's own project's name"
  attr :grant, :any, default: nil
  attr :request, :any, default: nil
  attr :me, :string, required: true, doc: "the viewer's id"
  attr :admin, :boolean, default: false, doc: "the viewer is an admin of the job's project"

  attr :words, :string,
    required: true,
    doc: "`Forge.Grants.words/1`: `implementing #2`, `this chat`"

  attr :error, :string, default: nil
  attr :now, :any, required: true

  def section(assigns) do
    facts = AccessWords.facts(assigns.project, assigns.grant)

    assigns =
      assign(assigns,
        facts: facts,
        withdraw: match?(%Grant{}, assigns.grant) and (assigns.admin or granter?(assigns))
      )

    ~H"""
    <section id={@id} class="job-stand-block access-card" aria-labelledby={"#{@id}-title"}>
      <.eyebrow id={"#{@id}-title"}>Access</.eyebrow>

      <dl class="access-facts">
        <div class="access-fact">
          <dt>Reaches</dt>
          <dd id={"#{@id}-reach"}>{@facts.reach}</dd>
        </div>
        <div class="access-fact">
          <dt>May</dt>
          <dd id={"#{@id}-may"}>{@facts.may}</dd>
        </div>
        <div class="access-fact">
          <dt>Git</dt>
          <dd id={"#{@id}-git"}>{@facts.git}</dd>
        </div>
        <div :if={@grant} class="access-fact">
          <dt>Granted by</dt>
          <dd id={"#{@id}-by"}>
            {AccessWords.granter(@grant)}, {Format.ago_phrase(@grant.inserted_at, @now)} · {AccessWords.how(
              @grant
            )}
          </dd>
        </div>
      </dl>

      <p :if={@grant} id={"#{@id}-recorded"} class="access-note">
        {AccessWords.recorded(@grant, @words)}
      </p>
      <p :if={!@grant} id={"#{@id}-none"} class="access-note">
        It holds no grant: every job starts with this.
      </p>

      <div :if={@request} id={"#{@id}-request"} class="access-card">
        <p id={"#{@id}-asked-at"} class="access-note">
          Asked {Format.ago_phrase(@request.inserted_at, @now)}, parked until someone decides.
        </p>
        <.request id={"#{@id}-ask"} request={@request} project={@project} grant={@grant} />
      </div>

      <.error_note :if={@error} id={"#{@id}-error"}>{@error}</.error_note>

      <div class="access-acts">
        <.button
          :if={@request}
          id={"#{@id}-review"}
          type="button"
          variant="decision"
          phx-click="grant:open"
          phx-value-job={@job.id}
          phx-value-from="request"
        >
          Review and grant
        </.button>
        <.button
          :if={!@request}
          id={"#{@id}-grant"}
          type="button"
          variant="outline"
          phx-click="grant:open"
          phx-value-job={@job.id}
          phx-value-from="grant"
        >
          {if @grant, do: "Change it", else: "Grant access"}
        </.button>
        <.confirm
          :if={@withdraw}
          id={"#{@id}-withdraw"}
          label="Withdraw"
          act="Withdraw it"
          sentence="Withdraw this grant now? The job's next use of it is refused."
          phx-click="access:withdraw"
          phx-value-job={@job.id}
        />
      </div>
    </section>
    """
  end

  defp granter?(%{grant: %Grant{granter_id: id}, me: id}), do: true
  defp granter?(_assigns), do: false
end
