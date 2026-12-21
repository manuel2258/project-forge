defmodule ForgeWeb.Diff do
  @moduledoc """
  A change between two commits: how it is read out of the repository, and how it is drawn.

  Three pages show one, read the same way, in one drawing: a repository commit's page and the
  Changes view of a ticket and of a conversation all draw `file_table/1` — `ForgeWeb.Diff.Files`,
  a live component whose rows each read and draw their own patch **when the row is opened**, tinted
  and numbered. What each says when there is no change to draw is the same sentence, from one place.

  **The list is read without a patch** (`build/3`: `git diff --numstat`, and the Git LFS pointers),
  so no limit on the change as a whole stops any file's patch from opening; the one file's patch is
  read by `patch/4` and bounded **per file**. Past the bound the row says how large the change is and
  links to the whole-file view (`ForgeWeb.WholeFile`), which has no limit. A patch that is not valid
  UTF-8 is drawn with each run of bytes that is not as U+FFFD and says so; it never reaches a page
  as it is. See `docs/design/ui.md` § Semantics that must not be lost and § Changes.
  """

  use Phoenix.Component

  alias Forge.Git

  # A hand-written file's change of a few thousand lines opens in place; a one-line minified file of
  # megabytes does not. A test sets its own for its own processes (`Forge.Config`).
  @max_patch_lines 5_000
  @max_patch_bytes 1024 * 1024
  @max_open_bytes 16 * 1024 * 1024

  @typedoc "What `build/3` returns: the change, or why it could not be read."
  @type t :: %{optional(:error) => term(), optional(atom()) => term()}

  @doc "Most changed lines (`+` and `−`) of a file that are drawn in place."
  @spec max_patch_lines() :: pos_integer()
  def max_patch_lines, do: bound(:max_patch_lines, @max_patch_lines)

  @doc "Most bytes of one file's patch that are drawn in place."
  @spec max_patch_bytes() :: pos_integer()
  def max_patch_bytes, do: bound(:max_patch_bytes, @max_patch_bytes)

  @doc "Most bytes of patches one Files table keeps open at once: past it, the earliest opened is closed."
  @spec max_open_bytes() :: pos_integer()
  def max_open_bytes, do: bound(:max_open_bytes, @max_open_bytes)

  defp bound(key, default), do: Forge.Config.get_env(__MODULE__, []) |> Keyword.get(key, default)

  @doc """
  Reads the list of the change from `base` to `head` out of `repo`: every file with its counts, and
  which are Git LFS. **No file's patch is read here**, and a rename is a removal and an addition
  (`renames: false`), so a row's own patch (`patch/4`) is the change to that path and nothing more.
  """
  @spec build(String.t(), String.t() | nil, String.t() | nil) :: t() | nil
  def build(_repo, nil, _head), do: nil
  def build(_repo, _base, nil), do: nil

  def build(repo, base, head) do
    case Git.diff_stat(repo, base, head, renames: false) do
      {:ok, stat} ->
        lfs = lfs_changes(repo, base, head)

        %{
          head: head,
          base: base,
          files: stat,
          lfs: lfs,
          added: total(stat, 1, lfs),
          removed: total(stat, 2, lfs)
        }

      {:error, reason} ->
        %{error: reason}
    end
  end

  # Git LFS files read as a size and have no patch or counts: a pointer's three lines are not what
  # the change did. Unreadable, they are the ordinary files git says they are.
  defp lfs_changes(repo, base, head) do
    case Git.lfs_changes(repo, base, head) do
      {:ok, lfs} -> lfs
      {:error, _reason} -> %{}
    end
  end

  defp total(stat, index, lfs) do
    stat
    |> Enum.reject(&Map.has_key?(lfs, elem(&1, 0)))
    |> Enum.map(&elem(&1, index))
    |> Enum.reject(&(&1 == :binary))
    |> Enum.sum()
  end

  @doc """
  The change file by file, for a table whose rows each open to their own patch:
  `%{path, added, removed, lfs, openable, past_bound}`, in the file table's order. `lfs` is
  `{old, new}` — the sizes of the objects a Git LFS file's pointers stand for, nil on a side that has
  none — and such a file has no counts. `openable` is a text file with a change to read; `past_bound`
  is one whose change is more than `max_patch_lines/0` lines, which is linked to its whole-file view
  instead of opened in place.
  """
  @spec files(t() | nil) :: [map()]
  def files(%{files: files} = diff) when is_list(files) do
    lfs = diff[:lfs] || %{}
    bound = max_patch_lines()

    for {path, added, removed} <- files do
      openable = not Map.has_key?(lfs, path) and is_integer(added) and added + removed > 0

      %{
        path: path,
        added: added,
        removed: removed,
        lfs: lfs[path],
        openable: openable,
        past_bound: openable and added + removed > bound
      }
    end
  end

  def files(_diff), do: []

  @typedoc "One file's patch, as `patch/4` reads it."
  @type patch ::
          {:ok, %{rows: [tuple()], text?: boolean(), bytes: non_neg_integer()}}
          | {:too_large, pos_integer()}
          | {:error, term()}

  @doc """
  One file's patch from `base` to `head`, as rows to draw (`numbered/1`). `path` is a row's, which
  is `Forge.Git.printable_path/1`'s form of git's, and is read back to what git has.

  `{:too_large, max}` when the patch passes `max_patch_bytes/0` — it is not read past that. When the
  patch is not valid UTF-8 (a latin-1 source file git diffs in full) each run of bytes that is not is
  U+FFFD (`ForgeCore.Document.printable/1`) and `text?` is false, so the row says so: those bytes
  would go out in the page's HTML, and through the socket
  `Phoenix.Socket.V2.JSONSerializer.encode!/1` raises on them in the socket's own process and takes
  every LiveView on the connection with it. It is this one file's patch that is changed.
  """
  @spec patch(String.t(), String.t(), String.t(), String.t()) :: patch()
  def patch(repo, base, head, path) do
    opts = [max_bytes: max_patch_bytes(), renames: false]

    case Git.diff(repo, base, head, [Git.unquote_path(path)], opts) do
      {:ok, text} ->
        {:ok,
         %{
           rows: text |> ForgeCore.Document.printable() |> patch_lines() |> numbered(),
           text?: ForgeCore.Document.text?(text),
           bytes: byte_size(text)
         }}

      {:error, {:too_large, max}} ->
        {:too_large, max}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp patch_lines(patch) do
    for line <- String.split(patch, "\n") do
      # A CRLF file's rows end in `\r`, which is no part of the line: the whole-file view
      # (`Forge.Git.blob_lines/5`) and `ForgeWeb.Code` take it off too. (Git's hunk header never
      # carries one; trimming it as well is harmless.)
      line = String.trim_trailing(line, "\r")

      case Regex.run(~r/^@@ -\d+(?:,\d+)? \+(\d+)/, line) do
        [_all, start] -> {:hunk, line, String.to_integer(start)}
        nil -> {:line, line}
      end
    end
  end

  @doc """
  A file's patch as rows to draw: `{:hunk, header, line}` as `files/1` has it, and every line
  inside a hunk as `{:add | :del | :ctx | :meta, number, text}` — its number on the new side, or
  the old side's for a line taken out, and its text without the sign and without a trailing `\r`. The header lines before the
  first hunk (`diff --git`, `index`, `---`, `+++`) are the file's name again and are dropped;
  `\ No newline at end of file` is `:meta`, numbered nil.
  """
  @spec numbered([tuple()]) :: [tuple()]
  def numbered(lines) do
    {rows, _at} =
      Enum.flat_map_reduce(lines, nil, fn
        {:hunk, header, new}, _at -> {[{:hunk, header, new}], {old_start(header), new}}
        {:line, _text}, nil -> {[], nil}
        {:line, "+" <> text}, {old, new} -> {[{:add, new, text}], {old, new + 1}}
        {:line, "-" <> text}, {old, new} -> {[{:del, old, text}], {old + 1, new}}
        {:line, " " <> text}, {old, new} -> {[{:ctx, new, text}], {old + 1, new + 1}}
        {:line, ""}, at -> {[], at}
        {:line, text}, at -> {[{:meta, nil, text}], at}
      end)

    rows
  end

  defp old_start(header) do
    case Regex.run(~r/^@@ -(\d+)/, header) do
      [_all, start] -> String.to_integer(start)
      nil -> 0
    end
  end

  @doc """
  The Changes view's file list (`docs/design/ui.md` § Changes): never truncated, each file's
  `+ −`, each row opening its own patch in place — read when the row is opened, rows tinted at 10 %
  for lines added and taken out, numbered, wrapping rather than scrolling sideways — and, when `ask`
  names an event, *Ask about this* beside each row and each hunk header. It is the live component
  `ForgeWeb.Diff.Files`; `repo` is where it reads patches from, and `whole_href` says where a path's
  whole-file view is, on its diff side.

  The control is beside the row and never inside it: a row that expands is a control of its
  own, and one tap meaning two things is what `ui.md` § The affordance rule exists to prevent.
  """
  attr :repo, :string, required: true
  attr :diff, :map, required: true
  attr :id, :string, default: "changes-files"
  attr :ask, :string, default: nil, doc: "the event *Ask about this* sends, with `ref`"
  attr :whole_href, :any, required: true, doc: "`(path -> where its whole-file view is)`"

  def file_table(assigns) do
    ~H"""
    <.live_component
      module={ForgeWeb.Diff.Files}
      id={"#{@id}-component"}
      list_id={@id}
      repo={@repo}
      diff={@diff}
      ask={@ask}
      whole_href={@whole_href}
    />
    """
  end

  @doc "`+`, `−` or nothing: what a patch line's sign column says."
  @spec sign(atom()) :: String.t()
  def sign(:add), do: "+"
  def sign(:del), do: "−"
  def sign(_kind), do: ""

  @doc """
  A path as the design draws one: its directory muted, its name at full ink. It wraps after a `/`
  only (`ForgeWeb.Operator.Components.breakable/1`), so a narrow phone draws `assets/audio/` over
  `boom.ogg` and never `assets/audio/b` over `oom.ogg`; a part longer than the line still wraps
  inside itself.
  """
  attr :path, :string, required: true

  def path_name(assigns) do
    assigns = assign(assigns, split: split_path(assigns.path))

    ~H"""
    <span class="diff-path"><span :if={elem(@split, 0) != ""} class="diff-dir">{ForgeWeb.Operator.Components.breakable(
      elem(@split, 0)
    )}</span><wbr /><span class="ui-unbroken">{elem(@split, 1)}</span></span>
    """
  end

  defp split_path(path) do
    case String.split(path, "/") |> Enum.split(-1) do
      {[], [name]} -> {"", name}
      {dirs, [name]} -> {Enum.join(dirs, "/") <> "/", name}
    end
  end

  attr :added, :any, required: true
  attr :removed, :any, required: true

  @doc "A row's `+ −`, or *binary*: `--numstat` says `-` for a binary file, which `Git` reads as `:binary`."
  def counts(%{added: :binary} = assigns) do
    ~H"""
    <span class="diff-binary">binary</span>
    """
  end

  def counts(assigns) do
    ~H"""
    <ForgeWeb.UI.Data.diff_stat added={@added} removed={@removed} />
    """
  end

  attr :diff, :map, required: true
  attr :class, :string, default: nil

  @doc "Why a change has no rows: it could not be read, or it changes nothing."
  def unreadable(assigns) do
    ~H"""
    <p :if={@diff[:error]} class={["text-sm/[1.55] text-danger", @class]}>
      The change cannot be read from the repository: {inspect(@diff[:error])}
    </p>

    <p :if={@diff[:files] == []} class={["text-sm/[1.55] text-ink-2", @class]}>
      The branch changes nothing against its base.
    </p>
    """
  end

  @doc "The strip's summary of a change: `+added −removed over N files`, when there is one."
  attr :diff, :any, required: true

  def stat(assigns) do
    ~H"""
    <span :if={@diff[:files]}>
      +{@diff.added} −{@diff.removed} over {length(@diff.files)} {if length(@diff.files) == 1,
        do: "file",
        else: "files"}
    </span>
    """
  end

  @doc "How many files a change touches — its Changes tab's count — or 0 when there is none."
  @spec file_count(t() | nil) :: non_neg_integer()
  def file_count(%{files: files}) when is_list(files), do: length(files)
  def file_count(_diff), do: 0

  @doc """
  The commits from `base` to `head` in `repo`, newest first — or none when either end is not
  there to read, as a branch that was deleted is not.
  """
  @spec commits(String.t(), String.t() | nil, String.t()) :: [map()]
  def commits(_repo, nil, _head), do: []

  def commits(repo, base, head) do
    case Git.log(repo, base, head) do
      {:ok, commits} -> commits
      {:error, _gone} -> []
    end
  end

  attr :event, :string, required: true
  attr :ref, :string, required: true

  @doc "*Ask* about `ref` — a path, or `path:line` for a hunk."
  def ask_button(assigns) do
    ~H"""
    <button
      type="button"
      phx-click={@event}
      phx-value-ref={@ref}
      aria-label={"Ask about #{@ref}"}
      class="diff-ask-button"
    >
      Ask
    </button>
    """
  end

  @doc """
  One commit as every list of them draws it (`10a`): its subject, and under it the short sha, the
  author and how long ago it was committed — with a chevron, and the whole row a link, when
  `navigate` is given.

  Here rather than beside either of its two callers — a branch's commits on a work screen, and a
  repository's own history — because the two had drawn the same row with the same four class
  strings and two different sha lengths, and `short/1` exists so that there is one answer. A
  commit read before git was asked for its author has none, and the row then says nothing of it.
  """
  attr :commit, :map, required: true
  attr :now, :any, required: true, doc: "the moment ages are measured from"
  attr :navigate, :string, default: nil, doc: "where the row leads, when it leads anywhere"

  def commit_row(assigns) do
    ~H"""
    <.link
      :if={@navigate}
      navigate={@navigate}
      class="flex min-h-[52px] items-center gap-3 py-2 hover:bg-surface-2"
    >
      <.commit_fields commit={@commit} now={@now} />
      <span class="shrink-0 text-ink-3" aria-hidden="true">›</span>
    </.link>

    <div :if={is_nil(@navigate)} class="flex min-h-[52px] items-center gap-3 py-2">
      <.commit_fields commit={@commit} now={@now} />
    </div>
    """
  end

  attr :commit, :map, required: true
  attr :now, :any, required: true

  defp commit_fields(assigns) do
    ~H"""
    <span class="flex min-w-0 flex-1 flex-col gap-0.5">
      <span class="commit-subject break-words text-[14px]/[1.4] text-ink">{@commit.subject}</span>
      <span class="commit-meta font-mono text-[11.5px] text-ink-3">
        {short(@commit.sha)}<span :if={@commit[:author]}> · <span class="commit-author">{@commit.author}</span></span>
        · {ForgeWeb.Format.ago(@commit.at, @now)}
      </span>
    </span>
    """
  end

  @doc "The first twelve characters of a sha, for reading rather than for resolving."
  @spec short(String.t() | nil) :: String.t()
  def short(nil), do: "—"
  def short(sha), do: String.slice(sha, 0, 12)

  @doc "A size as a person reads it: `1.4 MB`, `12 KB`, `300 bytes`."
  @spec bytes(non_neg_integer()) :: String.t()
  def bytes(count) when count >= 1_048_576, do: "#{Float.round(count / 1_048_576, 1)} MB"
  def bytes(count) when count >= 1024, do: "#{div(count, 1024)} KB"
  def bytes(count), do: "#{count} bytes"
end
