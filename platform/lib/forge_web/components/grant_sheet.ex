defmodule ForgeWeb.Components.GrantSheet do
  @moduledoc """
  The grant sheet (`docs/design/ui.md` § Access › The grant sheet): **one form, the same wherever
  access is granted** — from a request in the queue, from the job page's Access section and from a
  chat's details — drawn from the foot of the frame over a scrim, as the way forward's sheet is, in
  the same classes (`way.css`).

  Its body scrolls inside the sheet and its foot holds **Cancel · ◆ Grant**, which stay in view
  with the keyboard up. The sheet is `ForgeWeb.Granting`'s `grant_sheet` assign and the form is
  `ForgeWeb.GrantParams`'.

  **Every value a job or a person typed — a reason, a project's name, a comment — is drawn through
  the template as text, never as markup.**
  """

  use Phoenix.Component

  import ForgeWeb.CoreComponents, only: [button: 1]
  import ForgeWeb.UI.Feedback, only: [error_note: 1, notice: 1]
  import ForgeWeb.UI.Forms, only: [segmented: 1, choice_row: 1]

  alias Forge.Tokens.Areas
  alias ForgeWeb.{AccessWords, GrantParams, TokenWords}

  attr :sheet, :any, required: true, doc: "`ForgeWeb.Granting`'s `grant_sheet`, or nil"

  def sheet(%{sheet: nil} = assigns), do: ~H""

  def sheet(assigns) do
    %{form: form, ctx: ctx, request: request, project: project} = assigns.sheet

    assigns =
      assign(assigns,
        p: GrantParams.draw(form),
        marks: GrantParams.marks(form, request, ctx),
        unreachable: GrantParams.unreachable(request, ctx),
        branch: project.default_branch,
        title: "Grant access to " <> assigns.sheet.words
      )

    ~H"""
    <div
      id="grant-sheet-wrap"
      class="way-wrap"
      phx-window-keydown="grant:close"
      phx-key="Escape"
    >
      <button
        type="button"
        class="way-scrim"
        phx-click="grant:close"
        aria-label="Close"
        tabindex="-1"
      />
      <section id="grant-sheet" class="way-sheet" aria-labelledby="grant-title">
        <.form
          for={%{}}
          as={:grant}
          id="grant-form"
          phx-change="grant:change"
          phx-submit="grant:submit"
          class="way-form"
        >
          <button type="button" class="frame-handle" phx-click="grant:close" aria-label="Fold">
            <span aria-hidden="true" />
          </button>
          <div class="way-body">
            <h2 id="grant-title" class="way-head grant-title">{@title}</h2>
            <input type="hidden" name="grant[job]" value={@sheet.job.id} />
            <input type="hidden" name="grant[request]" value={@sheet.request && @sheet.request.id} />
            <input type="hidden" name="grant[nonce]" value={@sheet.nonce} />

            <p :if={@sheet.request} id="grant-asked" class="way-head">
              <strong>It asked:</strong> {AccessWords.asked_line(@sheet.request)}
            </p>
            <p id="grant-holds" class="way-head">
              {AccessWords.holds(@sheet.project.name, @sheet.grant)}
            </p>

            <fieldset id="grant-reach" class="grant-field">
              <legend class="grant-legend">
                It reaches <.asked mark={@marks.reach} id="grant-reach-mark" />
              </legend>
              <.segmented
                id="grant-reach-choice"
                name="grant[reach]"
                size="md"
                value={@p["reach"]}
                options={[
                  {"its project", "project"},
                  {"chosen projects", "projects"},
                  {"every project", "every_project"}
                ]}
              />
              <p :if={@p["reach"] == "every_project"} class="grant-hint">
                Every project you are in, including those you join later.
              </p>
              <div :if={@p["reach"] == "projects"} id="grant-projects" class="grant-projects">
                <.choice_row
                  :for={project <- @sheet.ctx.projects}
                  id={"grant-project-#{project.id}"}
                  name="grant[projects][]"
                  value={project.id}
                  label={project.name}
                  multi
                  selected={project.id in @p["projects"]}
                />
              </div>
              <div :if={@unreachable != []} id="grant-unreachable" class="grant-projects">
                <.choice_row
                  :for={{name, index} <- Enum.with_index(@unreachable)}
                  id={"grant-unreachable-#{index}"}
                  name="grant[unreachable][]"
                  value={name}
                  label={name}
                  detail="you cannot grant this"
                  multi
                  selected={false}
                  disabled
                />
              </div>
            </fieldset>

            <fieldset id="grant-areas" class="grant-field">
              <legend class="grant-legend">There it may</legend>
              <div :for={area <- Areas.areas()} id={"grant-area-#{area}"} class="tok-area">
                <div class="tok-area-text">
                  <span class="tok-area-name">
                    {Areas.label(area)}
                    <.asked mark={@marks.areas[to_string(area)]} id={"grant-area-#{area}-mark"} />
                  </span>
                  <span class="tok-hint">{TokenWords.area_hint(area)}</span>
                </div>
                <.segmented
                  id={"grant-area-#{area}-level"}
                  name={"grant[areas][#{area}]"}
                  size="md"
                  value={@p["areas"][to_string(area)]}
                  options={levels(area)}
                />
              </div>
            </fieldset>

            <fieldset id="grant-git" class="grant-field">
              <legend class="grant-legend">
                Git: it may <.asked mark={@marks.git} id="grant-git-mark" />
              </legend>
              <.choice_row
                :for={{value, label} <- AccessWords.git_rows(@branch)}
                id={"grant-git-#{value}"}
                name="grant[git]"
                value={value}
                label={label}
                selected={@p["git"] == value}
              />
              <.notice
                :if={@p["git"] == "admin"}
                id="grant-git-warning"
                tone="warning"
                title="It can merge to the default branch"
              >
                {AccessWords.admin_warning(@branch)}
              </.notice>
              <label :if={@p["git"] == "branch"} class="grant-select">
                <span class="grant-legend">Ticket</span>
                <select id="grant-ticket" name="grant[ticket]" class="ui-field-input">
                  <option value="">choose one</option>
                  <option
                    :for={ticket <- @sheet.ctx.tickets}
                    value={ticket.id}
                    selected={@p["ticket"] == ticket.id}
                  >
                    #{ticket.number} {ticket.title} · {ticket.project_name}
                  </option>
                </select>
              </label>
              <p
                :if={@p["git"] == "branch" and @sheet.ctx.tickets == []}
                class="grant-hint"
              >
                There is no open ticket to write the branch of.
              </p>
            </fieldset>

            <p id="grant-ends" class="grant-hint">
              It has no name and no expiry: the grant ends with the job.
            </p>

            <.error_note :if={@sheet.error} id="grant-error">{@sheet.error}</.error_note>
          </div>

          <div class="way-foot grant-foot">
            <.button
              id="grant-cancel"
              type="button"
              variant="outline"
              size="xl"
              phx-click="grant:close"
            >
              Cancel
            </.button>
            <.button
              id="grant-take"
              type="submit"
              variant="decision"
              size="xl"
              phx-disable-with="Granting…"
            >
              Grant
            </.button>
          </div>
        </.form>
      </section>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :mark, :string, default: nil

  defp asked(%{mark: nil} = assigns), do: ~H""

  defp asked(assigns) do
    ~H"""
    <span id={@id} class="grant-asked">{@mark}</span>
    """
  end

  defp levels(:decisions), do: [{"none", "none"}, {"write", "write"}]
  defp levels(_area), do: [{"none", "none"}, {"read", "read"}, {"write", "write"}]
end
