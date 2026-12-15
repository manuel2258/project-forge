defmodule ForgeWeb.WholeFile do
  @moduledoc """
  One file of a change, read whole, with no limit on its size (`docs/design/ui.md` § Changes): the
  page an excerpt's *Whole file ›* opens, and where a Files row whose patch is too large to draw in
  place leads.

  **A slice at a time.** The file's rows are a stream of 400 at a time, loaded as the reader scrolls
  — in either direction, and after a jump into the middle (an excerpt's lines, the first change, the
  line the reader was at when they switched side) — so a file of 250,000 lines opens with nothing
  sent or drawn but the slice around the place it opens at. At most 1,600 rows are in the page:
  loading past that drops the rows at the other end. Text is read through `Forge.Git.blob_lines/5`,
  which stops reading the blob after the slice (from its top: git cannot start in the middle of a
  blob) and keeps no more than `Forge.Git.max_line_bytes/0` of a line, cutting and marking a longer
  one. What a file is — its hunks — is `Forge.Git.hunks/4`, which reads the whole of git's diff of
  it and keeps only its headers.

  **Two sides** (`ForgeWeb.WholeFile.Rows`): **File**, the file as the change leaves it with the lines
  it added tinted, and **Diff**, the same file with the lines the change removed put back in place.
  The switch is two links and changes nothing else: the address names the side, the lines to mark,
  and the line the reader was at (`at`, `off`), so a reload or a shared link shows the same place.

  **At the pair of commits the list came from.** `base` and `head` are the host's, named in the
  address and never looked up again, so a branch that moves under a reader changes nothing they are
  reading, and every slice is read at the same two commits.

  **Text only.** A binary file, a Git LFS file and a path that is in neither commit say so and have
  no rows. Text that is not UTF-8 is drawn with each run of bytes that is not as U+FFFD, with a note,
  because those bytes would otherwise reach a page and a socket that cannot carry them. Lines are
  coloured by the browser, near the screen only (`assets/js/code_colour.js`).
  """

  use Phoenix.LiveComponent

  alias Forge.Git
  alias Forge.Git.Lfs.Pointer
  alias ForgeWeb.{Blob, Code, CodeLanguage, Diff}
  alias ForgeWeb.WholeFile.Rows

  # Rows a read brings, rows kept in the page, rows above the place a view opens at, and how much
  # earlier text the colouring may ask for after a jump (`context`).
  @slice 400
  @keep 1_600
  @above 40
  @context_lines 2_000
  @context_bytes 256 * 1024

  @doc "Rows one read brings."
  @spec slice() :: pos_integer()
  def slice, do: @slice

  @doc "Most rows the page holds at once."
  @spec keep() :: pos_integer()
  def keep, do: @keep

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> stream_configure(:rows, dom_id: & &1.id)
     |> stream(:rows, [])
     |> assign(key: nil, info_key: nil, info: nil, window: 0, lo: 0, hi: 0, more: false)
     |> assign(scrubbed: false, focus: nil)}
  end

  @impl true
  def update(assigns, socket) do
    socket = socket |> assign(at: nil, off: nil, marked: nil) |> assign(assigns)
    a = socket.assigns
    key = {a.repo, a.base, a.head, a.path, a.side, a.at, a.off, a.marked}
    if key == a.key, do: {:ok, socket}, else: {:ok, socket |> assign(key: key) |> load()}
  end

  # -- reading -------------------------------------------------------------------------------

  defp load(socket) do
    socket = ensure_info(socket)
    %{info: info, side: side} = socket.assigns

    if info.kind == :text do
      focus = focus_index(socket)
      lo = max(focus - @above, 0)
      read = read_window(socket, lo, @slice)

      socket
      |> assign(
        window: socket.assigns.window + 1,
        lo: lo,
        hi: lo + length(read.rows),
        more: read.more,
        scrubbed: read.scrubbed,
        focus: if(side == :diff or socket.assigns.at, do: focus)
      )
      |> stream(:rows, rows(socket, read.rows, lo), reset: true)
    else
      socket
      |> assign(window: socket.assigns.window + 1, lo: 0, hi: 0, more: false, scrubbed: false)
      |> stream(:rows, [], reset: true)
    end
  end

  # What a file is, read once for a pair and a path and kept while only the side or the place
  # changes: its hunks and what is at each commit.
  defp ensure_info(
         %{assigns: %{info_key: key, repo: repo, base: base, head: head, path: path}} = socket
       )
       when key == {repo, base, head, path},
       do: socket

  defp ensure_info(%{assigns: %{repo: repo, base: base, head: head, path: path}} = socket),
    do: assign(socket, info_key: {repo, base, head, path}, info: info(repo, base, head, path))

  @doc false
  # `%{kind, model, deleted?, digits}`; kind is `:text`, `:binary`, `{:lfs, size}`, `:missing` or
  # `:unreadable`.
  @spec info(String.t(), String.t(), String.t(), String.t()) :: map()
  def info(repo, base, head, path) do
    path = Git.unquote_path(path)
    new = blob(repo, head, path)
    old = blob(repo, base, path)

    # A path in neither commit is a miss, and is not asked of `git diff`: a path that climbs out of
    # the tree (`../x`) is an error there, which would read as "could not be read" and not as a miss.
    if new == :missing and old == :missing do
      %{kind: :missing, model: Rows.new([]), deleted?: false, digits: 3}
    else
      changed(repo, base, head, path, new, old)
    end
  end

  defp changed(repo, base, head, path, new, old) do
    case Git.hunks(repo, base, head, path) do
      {:ok, hunks} ->
        {kind, deleted?} =
          case {new, old} do
            {:missing, old} -> {kind_of(old), true}
            {new, _old} -> {kind_of(new), false}
          end

        %{
          kind: kind,
          model: Rows.new(hunks),
          deleted?: deleted?,
          digits: digits(size_of(new), size_of(old))
        }

      {:error, _reason} ->
        %{kind: :unreadable, model: Rows.new([]), deleted?: false, digits: 3}
    end
  end

  # `:missing`, `:binary`, `{:lfs, size}` or `{:blob, bytes}` at one commit. A blob under 1024 bytes is read
  # to know whether it is a Git LFS pointer, as `ForgeWeb.Blob` does.
  defp blob(repo, commit, path) do
    case Git.blob_size(repo, commit, path) do
      {:ok, bytes} when bytes < 1024 ->
        with {:ok, text} <- Git.show(repo, commit, path),
             {:ok, %{size: size}} <- Pointer.parse(text) do
          {:lfs, size}
        else
          _not_a_pointer -> binary_or_blob(repo, commit, path, bytes)
        end

      {:ok, bytes} ->
        binary_or_blob(repo, commit, path, bytes)

      {:error, :not_found} ->
        :missing
    end
  end

  # A NUL in the first bytes, as `Forge.Git.blob_lines/5` reads them (and git does): not text.
  defp binary_or_blob(repo, commit, path, bytes) do
    case Git.blob_lines(repo, commit, path, 1, 1) do
      {:ok, %{binary: true}} -> :binary
      _text_or_unreadable -> {:blob, bytes}
    end
  end

  defp kind_of({:lfs, size}), do: {:lfs, size}
  defp kind_of(:binary), do: :binary
  defp kind_of({:blob, _bytes}), do: :text

  defp size_of({:blob, bytes}), do: bytes
  defp size_of(_other), do: 0

  # Lines are never more than the bytes, so the number of digits of the larger file bounds the
  # gutter; at least three, so a short file's numbers do not crowd.
  defp digits(a, b), do: max(3, a |> max(b) |> Integer.to_string() |> String.length()) |> min(9)

  # The row the view opens around: the line the reader was at, the first line an excerpt marked, or
  # the first change on Diff — the first line on File.
  defp focus_index(%{assigns: %{info: %{model: model}, side: side, at: at, marked: marked}}) do
    cond do
      at -> Rows.index_for_new_line(model, side, max(at, 1))
      marked -> Rows.index_for_new_line(model, side, max(marked.first, 1))
      side == :diff -> Rows.first_change(model, :diff)
      true -> 0
    end
  end

  # `%{rows, more, scrubbed}`: the rows of the window from row `lo`, with their text. The path is
  # the one a row of the list carries, in `Forge.Git.printable_path/1`'s form: git is asked for the
  # path it has.
  defp read_window(%{assigns: a}, lo, count) do
    %{repo: repo, base: base, head: head, side: side, info: info} = a
    path = Git.unquote_path(a.path)
    rows = Rows.slice(info.model, side, lo, count)
    {new_range, old_range} = Rows.ranges(rows)

    {new, new_more} = lines(repo, head, path, new_range)
    {old, _old_more} = lines(repo, base, path, old_range)

    assembled = Rows.assemble(rows, new, old)

    scrubbed =
      Enum.any?(assembled, fn {_kind, _n, text} -> not ForgeCore.Document.text?(text) end)

    %{
      rows:
        Enum.map(assembled, fn {kind, n, text} ->
          {kind, n, ForgeCore.Document.printable(text)}
        end),
      more: new_more or (side == :diff and diff_continues?(a, path, new_range, lo + count)),
      scrubbed: scrubbed
    }
  end

  # Whether Diff has a row at or after `index` when the window's own read did not say so: a removed
  # row, or — for a window of removed rows only, which read no new line to ask about — a line of the
  # file that follows them (the window may end exactly where the last removed block does).
  #
  # Equivalent mutant: without the `new_range == nil` guard a window that did read new lines peeks
  # too, but then `more` from that read (`new_more`) has already said what the peek would, so the
  # answer is the same and only a read is spent.
  defp diff_continues?(%{info: info} = a, path, new_range, index) do
    Rows.removed_beyond?(info.model, index) or
      (new_range == nil and new_line_at?(a, path, Rows.slice(info.model, :diff, index, 1)))
  end

  defp new_line_at?(a, path, [{:new, number, _added}]),
    do: match?({:ok, %{lines: [_line]}}, Git.blob_lines(a.repo, a.head, path, number, 1))

  defp new_line_at?(_a, _path, _row_or_none), do: false

  # `{{first, lines} | nil, more}`; a blob that is not there, or that is binary, has no lines.
  defp lines(_repo, _commit, _path, nil), do: {nil, false}

  defp lines(repo, commit, path, {first, count}) do
    case Git.blob_lines(repo, commit, path, first, count) do
      {:ok, %{lines: lines, more: more, binary: false}} -> {{first, lines}, more}
      _other -> {nil, false}
    end
  end

  # Rows for the stream, with the id each has on this side: its index, so a row is the same row
  # whichever slice brought it.
  defp rows(%{assigns: a}, rows, lo) do
    marked = a.marked

    for {{kind, number, text}, offset} <- Enum.with_index(rows, lo) do
      %{
        id: "#{a.id}-#{a.side}-#{offset}",
        kind: kind,
        number: number,
        text: text,
        marked: marked != nil and kind != :del and number in marked
      }
    end
  end

  # -- events --------------------------------------------------------------------------------

  @impl true
  def handle_event("next", %{"window" => window}, socket) do
    a = socket.assigns

    if (a.info && a.info.kind == :text) and a.more and window == a.window do
      read = read_window(socket, a.hi, @slice)
      hi = a.hi + length(read.rows)

      {:noreply,
       socket
       |> assign(
         hi: hi,
         lo: max(a.lo, hi - @keep),
         more: read.more,
         scrubbed: a.scrubbed or read.scrubbed
       )
       |> stream(:rows, rows(socket, read.rows, a.hi), at: -1, limit: -@keep)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("prev", %{"window" => window}, socket) do
    a = socket.assigns

    if (a.info && a.info.kind == :text) and a.lo > 0 and window == a.window do
      lo = max(a.lo - @slice, 0)
      read = read_window(socket, lo, a.lo - lo)
      hi = min(a.hi, lo + @keep)

      {:noreply,
       socket
       |> assign(lo: lo, hi: hi, more: a.more or hi < a.hi, scrubbed: a.scrubbed or read.scrubbed)
       |> stream(:rows, socket |> rows(read.rows, lo) |> Enum.reverse(), at: 0, limit: @keep)}
    else
      {:noreply, socket}
    end
  end

  # The text before a line of the new file, for the colouring to take the grammar's state from
  # after a jump: at most 2,000 lines and 256 KiB, the nearest ones.
  def handle_event("context", %{"before" => before}, socket) when is_integer(before) do
    a = socket.assigns
    last = before - 1

    reply =
      with true <- (a.info && a.info.kind == :text) and last >= 1,
           first = max(last - @context_lines + 1, 1),
           {:ok, %{lines: lines, binary: false}} <-
             Git.blob_lines(a.repo, a.head, Git.unquote_path(a.path), first, last - first + 1) do
        lines = lines |> Enum.map(&ForgeCore.Document.printable/1) |> newest(@context_bytes)
        %{first: last - length(lines) + 1, lines: lines}
      else
        _none -> %{first: before, lines: []}
      end

    {:reply, reply, socket}
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # The last of `lines` that fit in `bytes`.
  defp newest(lines, bytes) do
    {kept, _used} =
      lines
      |> Enum.reverse()
      |> Enum.reduce_while({[], 0}, fn line, {kept, used} ->
        used = used + byte_size(line) + 1
        if used > bytes, do: {:halt, {kept, used}}, else: {:cont, {[line | kept], used}}
      end)

    kept
  end

  # -- drawing -------------------------------------------------------------------------------

  @doc """
  The File · Diff switch: two links, `side_href` giving the address of each. The hook on the view
  adds the line the reader is at to the address when one is followed, so the place is kept.
  """
  attr :side, :atom, required: true
  attr :side_href, :any, required: true, doc: "`(:file | :diff -> address)`"

  def switch(assigns) do
    ~H"""
    <nav class="ui-seg ui-seg--sm wf-switch" aria-label="Show" data-wf-switch>
      <.link
        id="wf-side-file"
        patch={@side_href.(:file)}
        class="ui-seg-opt"
        aria-current={@side == :file && "page"}
      >
        File
      </.link>
      <.link
        id="wf-side-diff"
        patch={@side_href.(:diff)}
        class="ui-seg-opt"
        aria-current={@side == :diff && "page"}
      >
        Diff
      </.link>
    </nav>
    """
  end

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns,
        lang: CodeLanguage.for_path(assigns.path),
        digits: assigns.info && assigns.info.digits
      )

    ~H"""
    <section
      id={@id}
      class="wf"
      data-path={@path}
      data-side={@side}
      data-window={@window}
      data-focus={@focus}
      data-off={@at && @off}
      data-marked={@marked && "#{@marked.first}-#{@marked.last}"}
      phx-hook=".WholeFile"
      phx-target={@myself}
    >
      <p :if={@info.kind == :text and @scrubbed} class="wf-note" data-not-utf8>
        This file is not UTF-8; what could not be read is shown as �.
      </p>
      <p :if={@info.kind == :text and @info.deleted? and @side == :file} class="wf-note" data-deleted>
        This change deletes <code>{@path}</code>.
      </p>

      <div :if={@info.kind == :text}>
        <div :if={@lo > 0} class="wf-edge" data-edge="top">Loading lines…</div>
        <div
          id={"#{@id}-rows"}
          class="code wf-rows"
          translate="no"
          phx-update="stream"
          data-code-lang={@lang}
          data-code-kind={@lang && "stream"}
          style={"--code-gutter: calc(#{@digits}ch + 8px)"}
        >
          <div
            :for={{dom_id, row} <- @streams.rows}
            id={dom_id}
            class={[
              "code-line",
              "code-line--#{row.kind}",
              row.marked && "code-line--marked"
            ]}
            data-line={row.kind != :del && row.number}
            data-old={row.kind == :del && row.number}
          >
            <span class="code-number" aria-hidden="true">{row.number}</span><span
              class="code-sign"
              aria-hidden="true"
            >{sign(row.kind)}</span><span class="code-text" style={"--hang: #{Code.hang(row.text)}ch"}>{row.text}</span>
          </div>
        </div>
        <div :if={@more} class="wf-edge" data-edge="bottom">Loading lines…</div>
      </div>

      <p :if={@info.kind == :binary} class="changes-empty">{@path} is not text this page can draw.</p>
      <p :if={match?({:lfs, _}, @info.kind)} class="changes-empty">
        {@path} is stored with Git LFS ({Blob.lfs_label(elem(@info.kind, 1))}); it is not shown here.
      </p>
      <p :if={@info.kind == :missing} class="changes-empty">
        {@path} is in neither of the two commits this change is between.
      </p>
      <p :if={@info.kind == :unreadable} class="changes-empty">
        {@path} cannot be read from the repository.
      </p>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".WholeFile">
        // The whole-file view's browser half (`ForgeWeb.WholeFile`):
        //  - opens at the place the server chose: the line the reader was at, an excerpt's lines, the
        //    first change — once per window, so a patch of the page leaves the reader where they are;
        //  - asks for the next slice when the bottom edge comes within a screen of the view, and for
        //    the one before when the top edge does, and keeps the reader's row where it was when rows
        //    are added above it;
        //  - adds the line the reader is at to a File · Diff link when it is followed, so the other
        //    side opens at the same line, a few pixels from where it was;
        //  - answers the colouring's `forge:code-context` with the text before a line.
        const ABOVE = 3

        export default {
          mounted() {
            this.window = null
            this.asked = {}
            this.scroller = this.el.closest("[id='changes']") || this.el.closest("main") || window
            this.io = new IntersectionObserver((entries) => {
              for (const entry of entries) if (entry.isIntersecting) this.load(entry.target.dataset.edge)
            }, {rootMargin: "900px 0px"})
            this.onClick = (event) => {
              const link = event.target.closest("[data-wf-switch] a")
              if (link) this.carry(link)
            }
            this.onContext = (event) => {
              const {before, done} = event.detail
              this.pushEventTo(this.el, "context", {before}, (reply) => done(reply))
            }
            document.addEventListener("click", this.onClick, true)
            this.el.addEventListener("forge:code-context", this.onContext)
            this.settle()
          },
          updated() { this.settle() },
          destroyed() {
            document.removeEventListener("click", this.onClick, true)
            this.io.disconnect()
          },
          settle() {
            const first = this.window !== this.el.dataset.window
            if (first) {
              this.window = this.el.dataset.window
              this.asked = {}
              this.open()
            } else if (this.pending && this.rows()[0]?.id !== this.pending.first) {
              this.restore()
            }
            this.io.disconnect()
            for (const edge of this.el.querySelectorAll("[data-edge]")) this.io.observe(edge)
          },
          rows() { return this.el.querySelectorAll(".wf-rows > .code-line") },
          load(edge) {
            const key = `${edge}:${this.window}:${this.rows().length}:${this.el.querySelector(".code-line")?.id}`
            if (this.asked[key]) return
            this.asked[key] = true
            if (edge === "top") {
              const row = this.firstVisible()
              this.pending = row && {id: row.id, top: row.getBoundingClientRect().top, first: this.rows()[0]?.id}
            }
            this.pushEventTo(this.el, edge === "top" ? "prev" : "next", {window: Number(this.window)})
          },
          // Rows added above the reader move them down by their height; put the row they were on back.
          restore() {
            const {id, top} = this.pending
            this.pending = null
            const row = document.getElementById(id)
            if (row) this.scrollBy(row.getBoundingClientRect().top - top)
          },
          scrollBy(dy) {
            if (Math.abs(dy) < 1) return
            if (this.scroller === window) window.scrollBy(0, dy)
            else this.scroller.scrollTop += dy
          },
          top() {
            const head = document.querySelector(".wf-head")
            const sticky = head ? head.getBoundingClientRect().bottom : 0
            const base = this.scroller === window ? 0 : this.scroller.getBoundingClientRect().top
            return Math.max(sticky, base)
          },
          firstVisible() {
            const line = this.top()
            for (const row of this.rows()) if (row.getBoundingClientRect().bottom > line) return row
            return null
          },
          // The first time a window is shown: the marked lines three above the first, the line the
          // reader was at, or the first change — the first row the server named, at the top.
          open() {
            const {focus, off, side} = this.el.dataset
            const exact = off !== undefined
            const focused = focus ? document.getElementById(`${this.el.id}-${side}-${focus}`) : null
            let row = exact ? focused : this.el.querySelector(".code-line--marked") || focused
            if (!row) return
            for (let i = 0; !exact && i < ABOVE && row.previousElementSibling; i++) row = row.previousElementSibling
            requestAnimationFrame(() => {
              // Under the sticky head, and where the reader had it when they switched side. The
              // distance is measured, not left to scrollIntoView: a row's own scroll-margin (the
              // code-line's 52px) would put it somewhere this arithmetic does not know.
              this.scrollBy(row.getBoundingClientRect().top - (this.top() - (exact ? Number(off) : 0)))
            })
          },
          carry(link) {
            const row = this.firstVisible()
            if (!row) return
            let line = row
            while (line && line.dataset.line === undefined) line = line.nextElementSibling
            if (!line) return
            const url = new URL(link.href, window.location.href)
            url.searchParams.set("at", line.dataset.line)
            url.searchParams.set("off", String(Math.max(0, Math.round(this.top() - line.getBoundingClientRect().top)) || 0))
            link.setAttribute("href", url.pathname + url.search + url.hash)
          }
        }
      </script>
    </section>
    """
  end

  defp sign(:add), do: "+"
  defp sign(:del), do: "−"
  defp sign(_kind), do: ""

  @doc """
  The whole-file view as a page draws it: the sticky head (the way back, the file, its counts and
  the switch) and the view under it. `address` makes the address of this same view from the extra
  parameters it is given — a side, the lines — so each host keeps its own address and the view
  adds the pair of commits it reads at.
  """
  attr :id, :string, required: true
  attr :repo, :string, required: true
  attr :base, :string, required: true
  attr :head, :string, required: true
  attr :path, :string, required: true
  attr :side, :atom, required: true
  attr :at, :integer, default: nil
  attr :off, :integer, default: nil
  attr :marked, :any, default: nil, doc: "a range of lines to mark, or nil"
  attr :back_label, :string, required: true
  attr :back_href, :string, required: true
  attr :stat, :any, default: nil, doc: "`{added, removed}` or nil"
  attr :address, :any, required: true, doc: "`(keyword -> address of this view)`"

  def page(assigns) do
    marked = assigns.marked

    assigns =
      assign(assigns,
        side_href: fn side ->
          assigns.address.(
            [side: Atom.to_string(side)] ++
              if(marked, do: [lines: "#{marked.first}-#{marked.last}"], else: [])
          )
        end
      )

    ~H"""
    <.head
      back_label={@back_label}
      back_href={@back_href}
      path={@path}
      stat={@stat}
      side={@side}
      side_href={@side_href}
    />
    <.live_component
      module={__MODULE__}
      id={@id}
      repo={@repo}
      base={@base}
      head={@head}
      path={@path}
      side={@side}
      at={@at}
      off={@off}
      marked={@marked}
    />
    """
  end

  attr :back_label, :string, required: true
  attr :back_href, :string, required: true
  attr :path, :string, required: true
  attr :stat, :any, default: nil, doc: "`{added, removed}` or nil"
  attr :side, :atom, required: true
  attr :side_href, :any, required: true

  defp head(assigns) do
    ~H"""
    <header id="wf-head" class="changes-file-head wf-head">
      <.link id="changes-back" patch={@back_href} class="changes-back">‹ {@back_label}</.link>
      <Diff.path_name path={@path} />
      <span :if={@stat} class="changes-file-stat">
        <ForgeWeb.UI.Data.diff_stat added={elem(@stat, 0)} removed={elem(@stat, 1)} />
      </span>
      <.switch side={@side} side_href={@side_href} />
    </header>
    """
  end
end
