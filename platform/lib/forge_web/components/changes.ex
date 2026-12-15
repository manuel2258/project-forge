defmodule ForgeWeb.Changes do
  @moduledoc """
  A ticket's Changes view (`docs/design/ui.md` § Changes, `19d`–`19g`, `18b`, `18f`): **the review
  page and Changes are one view**, under a switch of **Presentation · Files · Commits**.

  It opens on the presentation while the ticket is in review and has one — what waits is
  an approval of the change — and otherwise on Files, with Presentation dimmed and the reason.
  Every excerpt of the presentation links to its whole file at the changeset's commit, the lines
  it showed marked and a way back to its paragraph; on a wide screen the file sits beside the
  presentation and follows the paragraph in view. Files carries, beneath the list, what the merge
  approval needs beside the diff (`docs/decisions.md`): the documents the change was built from,
  the questions answered and the ticket's usage.

  What each sub-view reads is read only while that sub-view is on screen: a presentation is
  paragraphs of Markdown and some git, Files the list of the change and nothing of any file's patch
  (a row's own is read when it is opened, `ForgeWeb.Diff.Files`), the whole file a slice at a time
  as it is scrolled (`ForgeWeb.WholeFile`), the documents a render each, and the ticket's page loads
  again on every change to the ticket.
  """

  use ForgeWeb, :html

  alias Forge.{Artifacts, Projects}
  alias ForgeWeb.{Diff, FileType, Format, Presentation, WholeFile, WorkScreen}
  alias Phoenix.LiveView.JS

  @subs ~w(presentation files commits)

  # -- the page's state ----------------------------------------------------------------------

  @doc """
  What the address says about Changes: the sub-view, the file opened whole, the lines to mark
  in it and the paragraph it was opened from, and for the whole file its `side` (`file` or `diff`),
  the pair of commits `base` and `head` it is read at, and where the reader was (`at`, `off`).
  Anything else in the address is ignored.

  **The pair is full-length hex or nothing** (`pair/1`): it is read in the repository of this
  project, which any member can already read at any commit, and it goes into no command but git's
  object names. A link without one reads the file at the pair the list was read at.
  """
  @spec params(map()) :: map()
  def params(params) do
    %{
      sub: if(params["sub"] in @subs, do: params["sub"]),
      file: blank_to_nil(params["file"]),
      lines: Presentation.range(params["lines"]),
      para: para(params["para"]),
      side: if(params["side"] == "diff", do: :diff, else: :file),
      pair: pair(params["base"], params["head"]),
      at: number(params["at"]),
      off: number(params["off"])
    }
  end

  # An anchor this page writes, `para-<n>-<i>`, and nothing else: it goes back into a link.
  defp para(value) when is_binary(value),
    do: if(Regex.match?(~r/\Apara-\d{1,4}-\d{1,6}\z/, value), do: value)

  defp para(_none), do: nil

  defp pair(base, head) when is_binary(base) and is_binary(head),
    do: if(object_name?(base) and object_name?(head), do: {base, head})

  defp pair(_base, _head), do: nil

  # A commit's name in full — 40 hex digits, or 64 — and not an abbreviation or a ref: the pair comes
  # off the address and is what every slice is read at.
  defp object_name?(value), do: Regex.match?(~r/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/, value)

  # Seven digits at most, as a range's: a number off the address is never arithmetic on a megabyte.
  defp number(value) when is_binary(value) do
    if Regex.match?(~r/\A\d{1,7}\z/, value), do: String.to_integer(value)
  end

  defp number(_none), do: nil

  defp blank_to_nil(value) when value in [nil, ""], do: nil
  defp blank_to_nil(value) when is_binary(value), do: value
  defp blank_to_nil(_other), do: nil

  @doc "The assigns a page starts with: nothing read, nothing followed."
  @spec init(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def init(socket) do
    Phoenix.Component.assign(socket,
      changes_params: params(%{}),
      changes: nil,
      changes_key: nil,
      changes_default: nil,
      follow: nil
    )
  end

  @doc """
  Forgets the sub-view chosen when none was named, so the next `load/1` chooses it again: as the
  page is opened or navigated, and after the person's own decision — never because the ticket
  changed under a reader (`docs/design/ui.md` § The ticket).
  """
  @spec choose_again(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def choose_again(socket), do: Phoenix.Component.assign(socket, changes_default: nil)

  @doc """
  Reads what the sub-view on screen needs (see the module doc), from the page's `project`,
  `ticket`, `workflow`, `artifacts`, `changeset`, `diff` and `decision`. A presentation is built
  again only when what it is built from changed: its versions, the commit, the diff.
  """
  @spec load(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def load(%{assigns: assigns} = socket) do
    presented = Presentation.any?(assigns.artifacts)
    # With nothing named, the sub-view chosen first is kept: someone reading Files is not moved
    # to Presentation when an approval arrives. A kept Presentation the ticket no longer has is
    # still Files (`sub/3`).
    named = assigns.changes_params
    kept = assigns[:changes_default]
    unnamed? = is_nil(named.sub) and is_nil(named.file)

    sub =
      sub(
        if(unnamed? and kept, do: %{named | sub: kept}, else: named),
        presented,
        assigns.decision
      )

    socket =
      if unnamed? and is_nil(kept),
        do: Phoenix.Component.assign(socket, changes_default: sub),
        else: socket

    head = head(assigns.changeset)
    repo = Projects.repo_path(assigns.project)

    base = %{sub: sub, presented: presented, head: head, file: nil, presentations: []}

    {changes, key} =
      case sub do
        "presentation" -> presentations(assigns, base, repo)
        "files" -> {files(assigns, base, repo), nil}
        "commits" -> {base, nil}
      end

    Phoenix.Component.assign(socket, changes: changes, changes_key: key)
  end

  @doc """
  The sub-view on screen: the one the address names, unless it names a presentation there is
  none of; else Presentation while the ticket is in review and has one, else Files.
  """
  @spec sub(map(), boolean(), map() | nil) :: String.t()
  def sub(%{file: file}, _presented, _decision) when file != nil, do: "files"
  def sub(%{sub: "presentation"}, false, _decision), do: "files"
  def sub(%{sub: sub}, _presented, _decision) when sub != nil, do: sub

  def sub(_params, true, decision),
    do: if(in_review?(decision), do: "presentation", else: "files")

  def sub(_params, false, _decision), do: "files"

  # In review: what waits is an approval of the change — one that merges, or that pins the
  # changeset.
  defp in_review?(%{kind: :approval, merges: true}), do: true
  defp in_review?(%{kind: :approval, pins: pins}), do: Enum.any?(pins, & &1.changeset)
  defp in_review?(_none), do: false

  defp head(nil), do: nil
  defp head(changeset), do: Artifacts.commit(changeset)

  defp presentations(assigns, base, repo) do
    key =
      {base.head, assigns.ticket.base_commit,
       for(a <- assigns.artifacts, a.artifact.kind == :presentation, a.latest, do: a.latest.id)}

    shown =
      if key == assigns.changes_key and assigns.changes,
        do: assigns.changes.presentations,
        else:
          Presentation.build(
            assigns.project,
            assigns.ticket,
            repo,
            base.head,
            assigns.ticket.base_commit
          )

    {%{base | presentations: shown}, key}
  end

  defp files(%{changes_params: %{file: nil}} = assigns, base, _repo) do
    Map.merge(base, %{
      documents: documents(assigns.project, assigns.ticket),
      answers: Artifacts.answered(assigns.ticket.id)
    })
  end

  # The whole file, at the pair the address names — or, with none, at the ticket's base and the
  # changeset's commit, or before there is one the branch's head, which is what Files is showing then.
  defp files(%{changes_params: %{file: path} = params} = assigns, base, _repo) do
    {from, to} = params.pair || {assigns.ticket.base_commit, base.head || assigns.diff[:head]}
    %{base | file: %{path: path, base: from, head: to}}
  end

  # The chain the change was built from, in the order it was written, each marked with whether a
  # person approved it.
  defp documents(project, ticket) do
    scope = Forge.References.ticket_scope(project.name, ticket)

    for artifact <- Artifacts.list(ticket.id),
        artifact.kind == :document,
        version = Artifacts.latest(ticket.id, artifact.name),
        version != nil do
      %{
        name: artifact.name,
        version: version,
        approved: Artifacts.approved?(version),
        body: FileType.render_document(artifact.name, version, scope)
      }
    end
    |> Enum.sort_by(& &1.version.inserted_at, DateTime)
  end

  @doc """
  `changes:follow`: the file the wide screen's pane shows (`19g`), sent by the paragraph that
  comes into view and by the pane's file tabs. Reads nothing: the pane is a whole-file view
  (`ForgeWeb.WholeFile`) of the changeset's commit, which reads its own slices as it is scrolled.
  """
  @spec follow(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def follow(%{assigns: assigns} = socket, %{"path" => path} = params) when is_binary(path) do
    lines = Presentation.range(params["lines"])

    case assigns.follow do
      %{path: ^path, lines: ^lines} -> socket
      _other -> Phoenix.Component.assign(socket, follow: %{path: path, lines: lines})
    end
  end

  def follow(socket, _params), do: socket

  # -- drawing -------------------------------------------------------------------------------

  @doc "The view: the switch, then the sub-view on screen."
  def view(assigns) do
    assigns =
      assign(assigns,
        path: ~p"/tickets/#{assigns.project.name}/#{assigns.ticket.number}",
        repo: Projects.repo_path(assigns.project),
        files: Diff.file_count(assigns.diff)
      )

    ~H"""
    <div class={["changes", "changes--#{@changes.sub}"]} data-sub={@changes.sub}>
      <nav id="changes-switch" class="ui-seg ui-seg--md changes-switch" aria-label="Changes">
        <.link
          :if={@changes.presented}
          id="changes-sub-presentation"
          patch={"#{@path}?tab=changes&sub=presentation"}
          class="ui-seg-opt"
          aria-current={@changes.sub == "presentation" && "page"}
        >
          Presentation
        </.link>
        <span
          :if={!@changes.presented}
          id="changes-sub-presentation"
          class="ui-seg-opt changes-switch-off"
          aria-disabled="true"
          title="No presentation yet"
        >
          Presentation
        </span>
        <.link
          id="changes-sub-files"
          patch={"#{@path}?tab=changes&sub=files"}
          class="ui-seg-opt"
          aria-current={@changes.sub == "files" && "page"}
        >
          Files <span class="changes-switch-count">{@files}</span>
        </.link>
        <.link
          id="changes-sub-commits"
          patch={"#{@path}?tab=changes&sub=commits"}
          class="ui-seg-opt"
          aria-current={@changes.sub == "commits" && "page"}
        >
          Commits <span class="changes-switch-count">{length(@commits)}</span>
        </.link>
      </nav>

      <.presentation_view :if={@changes.sub == "presentation"} {assigns} />
      <.whole_file :if={@changes.sub == "files" and @changes.file != nil} {assigns} />
      <.files_view :if={@changes.sub == "files" and @changes.file == nil} {assigns} />
      <div :if={@changes.sub == "commits"} id="changes-commits">
        <WorkScreen.commits commits={@commits} now={@now} />
        <p :if={@commits == []} class="changes-empty">No commits on its branch since its base.</p>
      </div>
    </div>
    """
  end

  defp presentation_view(assigns) do
    assigns =
      assign(assigns,
        tabs:
          for(
            shown <- assigns.changes.presentations,
            block <- shown.blocks,
            quoted <- block.quotes,
            quoted.code != nil,
            uniq: true,
            do: quoted.path
          ),
        file_href: fn quoted, para ->
          "#{assigns.path}?" <>
            URI.encode_query(
              tab: "changes",
              sub: "files",
              file: quoted.path,
              lines: "#{quoted.from}-#{quoted.to}",
              para: para,
              side: "file",
              base: assigns.ticket.base_commit,
              head: assigns.changes.head
            )
        end
      )

    ~H"""
    <div id="changes-presentation" class="changes-pres-cols">
      <div class="changes-pres">
        <Presentation.presentation
          :for={shown <- @changes.presentations}
          shown={shown}
          source={
            ~p"/tickets/#{@project.name}/#{@ticket.number}/artifacts/#{shown.name}/#{shown.version.version}"
          }
          file_href={@file_href}
          follow="changes:follow"
        />
        <p :if={is_nil(@changes.head)} class="changes-empty">
          No job has produced a changeset on this ticket yet, so nothing it quotes can be drawn.
        </p>
      </div>

      <%!-- The wide screen's pane (`19g`): the whole file the paragraph in view points at. The
            hook reports that paragraph only from 1440 up, where the pane is drawn. --%>
      <aside id="changes-follow" class="changes-follow" phx-hook=".Follow">
        <nav :if={@tabs != []} class="changes-follow-tabs" aria-label="Quoted files">
          <button
            :for={path <- @tabs}
            type="button"
            class="changes-follow-tab"
            aria-current={@follow && @follow.path == path && "true"}
            phx-click="changes:follow"
            phx-value-path={path}
          >
            {Path.basename(path)}
          </button>
          <span class="changes-follow-hint">follows the paragraph in view</span>
        </nav>
        <.live_component
          :if={@follow && @changes.head}
          module={WholeFile}
          id="changes-follow-file"
          repo={@repo}
          base={@ticket.base_commit}
          head={@changes.head}
          path={@follow.path}
          side={:file}
          marked={@follow.lines}
        />
      </aside>
    </div>

    <script :type={Phoenix.LiveView.ColocatedHook} name=".Follow">
      // The pane beside the presentation follows the paragraph in view (`docs/design/ui.md`
      // § Changes, `19g`): the first paragraph with a quote whose top is in the upper part of the
      // scroller is the one followed. Only where the pane is drawn, so a phone reads no file.
      const WIDE = "(min-width: 1440px)"

      export default {
        mounted() {
          this.sent = null
          this.scroller = this.el.closest("[id='changes']") || window
          this.onScroll = () => {
            if (this.frame) return
            this.frame = requestAnimationFrame(() => { this.frame = null; this.pick() })
          }
          this.scroller.addEventListener("scroll", this.onScroll, {passive: true})
          window.addEventListener("resize", this.onScroll)
          this.pick()
        },
        updated() { this.pick() },
        destroyed() {
          this.scroller.removeEventListener("scroll", this.onScroll)
          window.removeEventListener("resize", this.onScroll)
        },
        pick() {
          if (!window.matchMedia(WIDE).matches) return
          const top = this.scroller === window ? 0 : this.scroller.getBoundingClientRect().top
          const paras = document.querySelectorAll("#changes-presentation [data-follow]")
          let chosen = null
          for (const para of paras) {
            const rect = para.getBoundingClientRect()
            if (rect.bottom > top + 24) { chosen = para; break }
          }
          if (!chosen) return
          const key = chosen.dataset.follow + ":" + chosen.dataset.followLines
          if (key === this.sent) return
          this.sent = key
          this.pushEvent("changes:follow", {path: chosen.dataset.follow, lines: chosen.dataset.followLines})
        }
      }
    </script>
    """
  end

  defp whole_file(assigns) do
    file = assigns.changes.file
    paths = for {path, _added, _removed} <- assigns.diff[:files] || [], do: path
    index = Enum.find_index(paths, &(&1 == file.path))
    params = assigns.changes_params
    path = assigns.path

    # The address of this same view, which `WholeFile.page/1` adds the side to.
    address = fn extra ->
      "#{path}?" <>
        URI.encode_query(
          [tab: "changes", sub: "files", file: file.path] ++
            extra ++ [base: file.base, head: file.head]
        )
    end

    assigns =
      assign(assigns,
        file: file,
        stat: stat(assigns.diff, file.path),
        index: index,
        count: length(paths),
        previous: index && index > 0 && Enum.at(paths, index - 1),
        next: index && Enum.at(paths, index + 1),
        marked: params.lines,
        address: address,
        neighbour: fn file_path ->
          "#{path}?" <>
            URI.encode_query(
              tab: "changes",
              sub: "files",
              file: file_path,
              side: params.side,
              base: file.base,
              head: file.head
            )
        end,
        back:
          if(params.para,
            do: "#{path}?tab=changes&sub=presentation##{params.para}"
          )
      )

    ~H"""
    <section id="changes-file" class="changes-file" data-path={@file.path}>
      <WholeFile.page
        id="changes-file-view"
        repo={@repo}
        base={@file.base}
        head={@file.head}
        path={@file.path}
        side={@changes_params.side}
        at={@changes_params.at}
        off={@changes_params.off}
        marked={@marked}
        back_label={if @back, do: "Presentation", else: "Files"}
        back_href={@back || "#{@path}?tab=changes&sub=files"}
        stat={@stat}
        address={@address}
      />
      <p :if={@marked} class="changes-file-note">The lines the presentation showed are marked.</p>

      <nav :if={@index} class="changes-file-foot" aria-label="Neighbouring files">
        <.link :if={@previous} patch={@neighbour.(@previous)} class="changes-file-prev">
          ‹ {Path.basename(@previous)}
        </.link>
        <span class="changes-file-at">{@index + 1} of {@count}</span>
        <.link :if={@next} patch={@neighbour.(@next)} class="changes-file-next">
          {Path.basename(@next)} ›
        </.link>
      </nav>
    </section>
    """
  end

  defp stat(diff, path) do
    case Enum.find(diff[:files] || [], &(elem(&1, 0) == path)) do
      {_path, added, removed} when is_integer(added) -> {added, removed}
      _binary_or_none -> nil
    end
  end

  defp files_view(assigns) do
    ~H"""
    <%!-- From 1440 the index and the patches are side by side (`18f`): the first patch opens by
          itself and the index marks the file in view, so the two columns are not the same list
          twice (UX pass, B21). Below 1440 the list is the map and every row starts closed. --%>
    <div id="changes-files-view" class="changes-files-cols" phx-hook=".FilesIndex">
      <nav
        :if={Diff.file_count(@diff) > 0}
        id="changes-index"
        class="changes-index"
        aria-label="Files"
      >
        <.eyebrow>Files · {Diff.file_count(@diff)}</.eyebrow>
        <button
          :for={{{path, added, removed}, index} <- Enum.with_index(@diff.files)}
          type="button"
          class="changes-index-row"
          data-index={index}
          phx-click={
            JS.set_attribute({"open", "open"}, to: "#changes-files-#{index} details")
            |> JS.focus(to: "#changes-files-#{index} summary")
          }
        >
          <Diff.path_name path={path} />
          <.diff_stat :if={is_integer(added)} added={added} removed={removed} />
        </button>
      </nav>

      <div class="changes-files-main">
        <%!-- First: it says what the list below is, so read after the list it explained nothing
              (UX pass, B28). --%>
        <p :if={!@changes.presented} id="changes-no-presentation" class="changes-empty">
          No presentation yet. Until one is written, this is the work in progress on {@ticket.branch}.
        </p>

        <.will_commit decision={@decision} />

        <Diff.file_table
          :if={@diff}
          repo={@repo}
          diff={@diff}
          ask="ask"
          whole_href={whole_href(@path, @diff)}
        />
        <p :if={!@diff} class="changes-empty">Its branch is not in the repository.</p>

        <.needs {assigns} />
      </div>
    </div>

    <script :type={Phoenix.LiveView.ColocatedHook} name=".FilesIndex">
      // Only where the index is drawn beside the patches. Opening the first patch is done once,
      // as the view mounts, and only when the reader has opened none: a patch never reopens what
      // they closed. The row marked is the last file whose top has passed the scroller's top.
      const WIDE = "(min-width: 1440px)"

      export default {
        mounted() {
          this.scroller = this.el.closest("[id='changes']") || window
          this.onScroll = () => {
            if (this.frame) return
            this.frame = requestAnimationFrame(() => { this.frame = null; this.mark() })
          }
          this.scroller.addEventListener("scroll", this.onScroll, {passive: true})
          if (window.matchMedia(WIDE).matches) {
            const all = this.el.querySelectorAll("#changes-files > li > details")
            if (all.length && ![...all].some((d) => d.open)) all[0].open = true
          }
          this.mark()
        },
        updated() { this.mark() },
        destroyed() { this.scroller.removeEventListener("scroll", this.onScroll) },
        mark() {
          if (!window.matchMedia(WIDE).matches) return
          const top = this.scroller === window ? 0 : this.scroller.getBoundingClientRect().top
          let current = null
          this.el.querySelectorAll("#changes-files > li").forEach((li, i) => {
            if (li.getBoundingClientRect().top <= top + 8 || current === null) current = i
          })
          this.el.querySelectorAll(".changes-index-row").forEach((row) => {
            if (Number(row.dataset.index) === current) row.setAttribute("aria-current", "true")
            else row.removeAttribute("aria-current")
          })
        }
      }
    </script>
    """
  end

  @doc """
  Where a path's whole-file view is, on its diff side, opened at its first change: a Files row whose
  patch is too large to draw in place leads here. The pair is the list's, so the view reads what the
  list counted, whatever the branch does meanwhile.
  """
  @spec whole_href(String.t(), map()) :: (String.t() -> String.t())
  def whole_href(path, diff) do
    fn file ->
      "#{path}?" <>
        URI.encode_query(
          tab: "changes",
          sub: "files",
          file: file,
          side: "diff",
          base: diff.base,
          head: diff.head
        )
    end
  end

  attr :decision, :any, required: true

  # What the merge will commit, read before anything else on a phone (`18b`): the one drawing of
  # a commit message (`WorkScreen.commit_message/1`), as the panel draws it beside Approve.
  defp will_commit(
         %{decision: %{kind: :approval, merges: true, commit_message: %{} = v}} = assigns
       ) do
    assigns = assign(assigns, :version, v)

    ~H"""
    <WorkScreen.commit_message version={@version} id="changes-will-commit" />
    """
  end

  defp will_commit(assigns), do: ~H""

  # Beside the diff, what the merge approval needs (`docs/decisions.md`): the documents it was
  # built from, the questions answered on the ticket, and what the ticket used.
  defp needs(assigns) do
    ~H"""
    <section :if={@changes.documents != []} id="changes-built-from" class="changes-needs">
      <.eyebrow>Built from</.eyebrow>
      <%!-- The page reloads on every change to its ticket, and a patch must not close what
            the reader opened (`ui.md` § Motion and structure). --%>
      <details
        :for={doc <- @changes.documents}
        id={"changes-doc-#{doc.name}"}
        class="changes-doc"
        phx-mounted={ForgeWeb.Actions.keep_open()}
      >
        <summary class="changes-doc-head">
          <FileType.file_icon artifact={%{name: doc.name, kind: :document}} />
          <span class="changes-doc-name">{doc.name}</span>
          <span class="changes-doc-version">v{doc.version.version}</span>
          <span :if={doc.approved} class="changes-doc-approved">✓ approved</span>
        </summary>
        <div class="changes-doc-body">
          <FileType.document_body body={doc.body} />
          <%!-- Its bytes, one button under what was read (`ui.md` § Reading an artifact). --%>
          <div class="peek-foot">
            <.link
              href={
                ~p"/tickets/#{@project.name}/#{@ticket.number}/artifacts/#{doc.name}/#{doc.version.version}"
              }
              class="changes-doc-source ui-btn ui-btn--outline ui-btn--md"
            >
              Raw
            </.link>
          </div>
        </div>
      </details>
    </section>

    <section id="changes-answers" class="changes-needs">
      <.eyebrow>Questions answered</.eyebrow>
      <ol :if={@changes.answers != []} class="changes-answers">
        <li :for={entry <- @changes.answers} class="changes-answer">
          <blockquote :if={entry.question.anchor} class="changes-answer-anchor">
            {entry.question.anchor}
          </blockquote>
          <p>{entry.question.text}</p>
          <p>
            <span class="text-ink-3">answered</span>
            <span :if={entry.answer.choice} class="font-mono text-[12.5px]">
              {entry.answer.choice}
            </span>
            <span :if={entry.answer.text}>{entry.answer.text}</span>
            <span :if={entry.answer.token_id} class="font-mono text-[12.5px] text-ink-3">
              · API · {entry.token_name}
            </span>
            <span :if={entry.answer.via_token_id} class="font-mono text-[12.5px] text-ink-3">
              · via token {Map.get(entry, :via_name)}
            </span>
          </p>
          <div class="changes-answer-meta">
            {entry.question.key} ·
            <%!-- The document it was asked in, read where it is (`ui.md` § Reading an artifact). --%>
            <ForgeWeb.Peek.peek
              id={ForgeWeb.Peek.id("answer-#{entry.question.key}", entry.artifact)}
              where={ForgeWeb.ArtifactRead.ticket(@project.name, @ticket)}
              name={entry.artifact}
              version={entry.version}
              kind={:document}
              class="changes-answer-doc"
            >
              {entry.artifact} v{entry.version}
            </ForgeWeb.Peek.peek>
          </div>
        </li>
      </ol>
      <p :if={@changes.answers == []} class="changes-empty">
        No question stopped a job on this ticket. Everything the agents needed, they had.
      </p>
    </section>

    <section id="changes-usage" class="changes-needs">
      <.eyebrow>Usage</.eyebrow>
      <%!-- At zero, said in words with no bar: a meter at `0` was the one zero left on the page
            (UX re-check #7). --%>
      <div class="changes-usage">
        <span class="changes-usage-figure">
          {Format.spent(@ticket.usage) || "nothing spent yet"}
        </span>
        <ForgeWeb.TicketViews.allowance
          :if={Format.spent(@ticket.usage)}
          ticket={@ticket}
          workflow={@workflow}
          class="changes-usage-bar"
        />
        <span class="changes-usage-cap">
          allowance {Format.allowance(@ticket, @workflow)}
        </span>
      </div>
    </section>
    """
  end
end
