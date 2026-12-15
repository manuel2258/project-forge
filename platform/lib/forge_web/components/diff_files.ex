defmodule ForgeWeb.Diff.Files do
  @moduledoc """
  The Changes view's file list as a live component (`docs/design/ui.md` § Changes): every file of a
  change with its `+ −`, and **a file's patch read only when its row is opened**, and only that
  file's.

  A row is a `<details>` that belongs to the reader (`ForgeWeb.Actions.keep_open/0`: a patch of the
  page leaves it as they left it). A hook on the list hears each row's `toggle` and sends `open`
  or `close` with the path and the pair of commits the list was read at; the component reads that
  one file's patch (`ForgeWeb.Diff.patch/4`) and draws it, and forgets it on `close`.

  - **A stale event does nothing.** An `open` whose pair is not the one the list is at — the branch
    moved after the reader tapped — is ignored; the hook asks again at the new pair when the page is
    patched, because a row still open and not loaded is asked for on every patch.
  - **When the pair moves**, every row that is open is read again at the new pair, and one that is no
    longer in the change is dropped.
  - **A table holds at most `ForgeWeb.Diff.max_open_bytes/0`** of patches: past it, the earliest
    opened is closed (and the row's `<details>` with it, by `diff:close`).
  - **A file past `ForgeWeb.Diff.max_patch_lines/0` lines of change is not opened here**: its row says
    so and links to its whole-file view, on its diff side, which has no limit. So does a file whose
    patch passes `ForgeWeb.Diff.max_patch_bytes/0`, said when it is opened.
  """

  use Phoenix.LiveComponent

  alias ForgeWeb.{CodeLanguage, Diff}

  @impl true
  def mount(socket), do: {:ok, assign(socket, opened: %{}, order: [], pair: nil)}

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, assigns)
    {:ok, socket |> assign(rows: Diff.files(socket.assigns.diff)) |> reconcile()}
  end

  # The list moved to another pair: read again what is open, at the pair the rows were read at.
  defp reconcile(%{assigns: %{diff: diff, pair: pair}} = socket) do
    now = pair_of(diff)

    cond do
      now == pair ->
        socket

      pair == nil ->
        assign(socket, pair: now)

      true ->
        openable =
          for %{path: path, openable: true, past_bound: false} <- socket.assigns.rows, do: path

        kept = Enum.filter(socket.assigns.order, &(&1 in openable))
        socket = assign(socket, pair: now, opened: %{}, order: [])
        Enum.reduce(kept, socket, &read(&2, &1))
    end
  end

  defp pair_of(%{base: base, head: head}), do: {base, head}
  defp pair_of(_diff), do: nil

  @impl true
  def handle_event("open", %{"path" => path, "base" => base, "head" => head}, socket)
      when is_binary(path) do
    %{pair: pair, rows: rows} = socket.assigns

    if {base, head} == pair and
         Enum.any?(rows, &(&1.path == path and &1.openable and not &1.past_bound)) do
      {:noreply, read(socket, path)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("close", %{"path" => path}, socket) when is_binary(path),
    do: {:noreply, forget(socket, path)}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp read(socket, path) do
    {base, head} = socket.assigns.pair
    result = Diff.patch(socket.assigns.repo, base, head, path)
    socket |> forget(path) |> keep(path, result) |> trim(path)
  end

  defp keep(socket, path, result) do
    assign(socket,
      opened: Map.put(socket.assigns.opened, path, result),
      order: socket.assigns.order ++ [path]
    )
  end

  defp forget(socket, path) do
    assign(socket,
      opened: Map.delete(socket.assigns.opened, path),
      order: List.delete(socket.assigns.order, path)
    )
  end

  # The earliest opened go when the table holds more than its share; the one just read stays.
  defp trim(socket, just_read) do
    %{opened: opened, order: order} = socket.assigns
    size = opened |> Map.values() |> Enum.map(&weight/1) |> Enum.sum()

    case order do
      [oldest | _] when oldest != just_read ->
        if size > Diff.max_open_bytes(),
          do: socket |> forget(oldest) |> close_row(oldest) |> trim(just_read),
          else: socket

      _within ->
        socket
    end
  end

  defp close_row(socket, path),
    do: push_event(socket, "diff:close", %{id: socket.assigns.list_id, path: path})

  defp weight({:ok, %{bytes: bytes}}), do: bytes
  defp weight(_other), do: 0

  @impl true
  def render(assigns) do
    ~H"""
    <div class="diff-table">
      <Diff.unreadable diff={@diff} />

      <ul
        :if={@rows != []}
        id={@list_id}
        class="diff-files"
        phx-hook=".Rows"
        phx-target={@myself}
        data-base={@diff.base}
        data-head={@diff.head}
      >
        <li
          :for={{row, index} <- Enum.with_index(@rows)}
          id={"#{@list_id}-#{index}"}
          class={["diff-file", @ask && "diff-file--ask"]}
          data-path={row.path}
        >
          <%!-- Open is the reader's (`keep_open/0`); `data-loaded` is the server's: the patch is
                here. A row that is open and not loaded is asked for by the hook. --%>
          <details
            :if={row.openable and not row.past_bound}
            class="diff-details"
            data-path={row.path}
            data-loaded={Map.has_key?(@opened, row.path) && ""}
            phx-mounted={ForgeWeb.Actions.keep_open()}
          >
            <summary class="diff-summary">
              <Diff.path_name path={row.path} />
              <Diff.counts added={row.added} removed={row.removed} />
              <span class="diff-chevron" aria-hidden="true">›</span>
            </summary>
            <.opened result={@opened[row.path]} row={row} ask={@ask} whole_href={@whole_href} />
          </details>

          <div :if={not row.openable or row.past_bound} class="diff-summary">
            <Diff.path_name path={row.path} />
            <span :if={row.lfs} class="diff-lfs" data-lfs>
              {ForgeWeb.Blob.lfs_label(elem(row.lfs, 0), elem(row.lfs, 1))}
            </span>
            <Diff.counts :if={!row.lfs} added={row.added} removed={row.removed} />
          </div>

          <p :if={row.past_bound} class="diff-note diff-note--past" data-past-bound>
            Too large to show here · <.link navigate={@whole_href.(row.path)}>Read it whole ›</.link>
          </p>

          <div :if={@ask} class="diff-ask">
            <Diff.ask_button event={@ask} ref={row.path} />
          </div>
        </li>
      </ul>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".Rows">
        // A row is the reader's to open (`ForgeWeb.Diff.Files`): its `toggle` — which does not
        // bubble, so it is heard in the capture phase — asks the component for that file's patch,
        // and tells it when the row is closed. A row that is open and has no patch is asked for on
        // every patch of the page, which is how a reconnect, a branch that moved and the wide
        // screen's first row opened by `.FilesIndex` all end with their patch.
        export default {
          mounted() {
            this.asked = new Set()
            this.onToggle = (event) => {
              const row = event.target
              if (row instanceof HTMLDetailsElement && row.classList.contains("diff-details")) this.sync(row)
            }
            this.el.addEventListener("toggle", this.onToggle, true)
            this.handleEvent("diff:close", ({id, path}) => {
              if (id !== this.el.id) return
              for (const row of this.rows()) if (row.dataset.path === path) row.open = false
            })
            this.scan()
          },
          updated() { this.scan() },
          reconnected() { this.asked.clear(); this.scan() },
          destroyed() { this.el.removeEventListener("toggle", this.onToggle, true) },
          rows() { return this.el.querySelectorAll("details.diff-details") },
          scan() { for (const row of this.rows()) if (row.open) this.sync(row) },
          sync(row) {
            const {base, head} = this.el.dataset
            const key = `${row.dataset.path}@${base}..${head}`
            if (row.open) {
              if (row.dataset.loaded !== undefined || this.asked.has(key)) return
              this.asked.add(key)
              this.pushEventTo(this.el, "open", {path: row.dataset.path, base, head})
            } else {
              this.asked.delete(key)
              this.pushEventTo(this.el, "close", {path: row.dataset.path})
            }
          }
        }
      </script>
    </div>
    """
  end

  attr :result, :any, required: true
  attr :row, :map, required: true
  attr :ask, :string, default: nil
  attr :whole_href, :any, required: true

  # What is under an open row: its patch, tinted and numbered, or the one sentence that says why
  # not. Nothing before the patch is read (`data-loaded` is what the page waits on).
  defp opened(%{result: {:ok, %{rows: rows, text?: text?}}} = assigns) do
    assigns =
      assign(assigns, rows: rows, text?: text?, lang: CodeLanguage.for_path(assigns.row.path))

    ~H"""
    <p :if={!@text?} class="diff-note" data-not-utf8>
      This file is not UTF-8; what could not be read is shown as �.
    </p>
    <%!-- No ligatures, as for every `pre` (base.css): `|>` drawn as a triangle is not
          what the file says. --%>
    <div class="diff-patch" data-code-lang={@lang} data-code-kind="patch">
      <%= for line <- @rows do %>
        <%= case line do %>
          <% {:hunk, header, number} -> %>
            <div class="diff-hunk" data-hunk={number}>
              <span class="diff-hunk-text">{header}</span>
              <Diff.ask_button :if={@ask} event={@ask} ref={"#{@row.path}:#{number}"} />
            </div>
          <% {kind, number, text} -> %>
            <div class={["diff-line", "diff-line--#{kind}"]}>
              <span class="diff-num" aria-hidden="true">{number}</span><span
                class="diff-sign"
                aria-hidden="true"
              >{Diff.sign(kind)}</span><span class="diff-text">{text}</span>
            </div>
        <% end %>
      <% end %>
    </div>
    """
  end

  defp opened(%{result: {:too_large, max}} = assigns) do
    assigns = assign(assigns, max: max)

    ~H"""
    <p class="diff-note" data-too-large>
      This file's change is more than {Diff.bytes(@max)}, too large to show here ·
      <.link navigate={@whole_href.(@row.path)}>Read it whole ›</.link>
    </p>
    """
  end

  defp opened(%{result: {:error, _reason}} = assigns) do
    ~H"""
    <p class="diff-note" data-unreadable>This file's change cannot be read from the repository.</p>
    """
  end

  defp opened(assigns), do: ~H""
end
