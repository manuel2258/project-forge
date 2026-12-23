defmodule Forge.Git.Memory.Unsupported do
  @moduledoc """
  What `Forge.Git.Memory` raises for a question it cannot answer the way git does
  (`docs/design/testing.md` § Seams: an in-memory implementation refuses and never guesses). A test
  that meets it needs the real git and is an end-to-end test; widening `Forge.Git.Memory` to answer
  it needs a contract case first, which both implementations must pass.
  """
  defexception [:message]
end

defmodule Forge.Git.Memory do
  @moduledoc """
  The in-memory implementation of `Forge.Git.Backend`: commits, trees and refs in a map, for the
  tests of the unit and integration tiers, which may start no process (`docs/design/testing.md`).

  **It refuses what it cannot answer faithfully** (`Forge.Git.Memory.Unsupported`): a patch where a line could be placed
  more than one way and one with a path git quotes (`Forge.Git.Memory.Patch`), a change set with both a deletion and an addition (git may pair
  them as a rename), a tree with a `.gitattributes`, a history with a merge commit where git's
  order of commits depends on their dates, a range with several best common ancestors, an
  abbreviated sha or a reflog in a rev, a glob in a pathspec, the content of a directory, and the
  tags, worktrees, hooks and mirrors that a bare repository on a disk has. Each refusal class is
  listed and asserted by `Forge.Git.BackendContract`.

  Object ids are git's own for blobs and trees (the same bytes, hashed the same way), so a tree's
  and a blob's id agree between the two implementations; a commit's id does too when its author,
  time and message do, which a contract test does not depend on.

  **Never compiled into a release**: it is in `test/support`.
  """

  @behaviour Forge.Git.Backend

  alias Forge.Git.Lfs.Pointer
  alias Forge.Git.Memory.{Patch, Store, Unsupported}

  @empty_tree "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
  @zero String.duplicate("0", 40)
  @tree_mode "40000"

  @root_message """
  Empty

  Made by forge so the default branch exists. Everything else starts from it: a ticket's base
  commit, a conversation's branch, and the merge that puts work back.
  """

  # Repositories --------------------------------------------------------------------------------

  @doc "Whether the repository at `path` is in memory: what `Forge.Git` routes by."
  @spec registered?(String.t()) :: boolean()
  def registered?(path), do: Store.member?(path)

  @impl true
  def init_bare(path) do
    unless Store.member?(path), do: Store.put(path, new_state("refs/heads/master"))
    :ok
  end

  @impl true
  def create_repository(path, %Forge.Projects.Project{default_branch: default} = project) do
    unless Store.member?(path), do: Store.put(path, new_state("refs/heads/" <> default))

    with :ok <- install_hooks(path, project),
         do: ensure_initial_commit(path, default)
  end

  # There are no hook files in memory (a hook refusing a push is an end-to-end test's); what the
  # hooks read, the default branch, is what is recorded, as `Forge.Git.Hooks.install/2` does.
  @impl true
  def install_hooks(path, %Forge.Projects.Project{default_branch: default}) do
    config_put(path, "forge.defaultBranch", default)
  end

  @impl true
  def drop_repository(path), do: Store.drop(path)

  @impl true
  def valid_branch_name?(name) when is_binary(name) do
    # `git check-ref-format --branch`: the name is `refs/heads/<name>`, so the rules of
    # git-check-ref-format(1) apply to it, and a leading dash and `HEAD` are refused besides. A name
    # such as `@{-1}` is refused too, there being no previous branch to name.
    name != "" and name != "HEAD" and not String.starts_with?(name, "-") and
      not String.contains?(name, ["..", "@{", "//", "\\"]) and
      not String.starts_with?(name, "/") and not String.ends_with?(name, ["/", "."]) and
      not String.contains?(name, [" ", "~", "^", ":", "?", "*", "["]) and
      not Regex.match?(~r/[\x00-\x1f\x7f]/, name) and
      Enum.all?(String.split(name, "/"), &valid_component?/1)
  end

  defp valid_component?(component),
    do: not String.starts_with?(component, ".") and not String.ends_with?(component, ".lock")

  @impl true
  def ensure_initial_commit(repo, branch) do
    Store.update(repo, fn state ->
      ref = "refs/heads/" <> branch

      if Map.has_key?(state.refs, ref) do
        {:ok, state}
      else
        {objects, tree} = put_tree(state.objects, [])
        now = System.os_time(:second)
        ident = {"forge", "forge@localhost", now}
        {objects, sha} = put_commit(objects, tree, [], ident, ident, @root_message)
        {:ok, %{state | objects: objects, refs: Map.put(state.refs, ref, sha)}}
      end
    end)
  end

  @impl true
  def empty_tree(repo, opts) do
    if Keyword.get(opts, :write, false) do
      Store.update(repo, fn state ->
        {objects, sha} = put_tree(state.objects, [])
        {{:ok, sha}, %{state | objects: objects}}
      end)
    else
      {:ok, @empty_tree}
    end
  end

  # What a test writes -------------------------------------------------------------------------

  @doc """
  A repository at `path` with `main` holding `files` (`%{path => content}`) in one commit: what
  `Forge.GitFixtures.seeded_repo/1` makes on a disk. Returns `path`.
  """
  @spec seed(String.t(), %{String.t() => binary() | nil}) :: String.t()
  def seed(path, files) do
    Store.put(path, new_state("refs/heads/main"))

    Store.update(path, fn state ->
      objects = state.objects

      {objects, entries} =
        write_files(objects, files |> Enum.reject(&is_nil(elem(&1, 1))) |> Map.new())

      {objects, tree} = put_tree_from_flat(objects, entries)
      ident = {"seed", "seed@forge", System.os_time(:second)}
      {objects, sha} = put_commit(objects, tree, [], ident, ident, "seed\n")
      {:ok, %{state | objects: objects, refs: %{"refs/heads/main" => sha}}}
    end)

    path
  end

  @doc """
  `files` committed onto `branch` over what it holds, and the new head: what
  `Forge.ProjectFixtures.commit_files!/4` does with git's plumbing. A path mapped to `nil` is
  removed. Options: `message`, `author` (a name, also the email's), `days_ago`, `from` (a branch to
  start at instead of its own head). Raises when the branch does not exist, or a removed path is
  not there, as the plumbing does.
  """
  @spec commit_files(String.t(), String.t(), map(), keyword()) :: String.t()
  def commit_files(repo, branch, files, opts \\ []) do
    author = Keyword.get(opts, :author, "look")
    ident = {author, "#{author}@example.invalid", commit_time(opts)}
    message = Keyword.get(opts, :message, "look: #{Enum.join(Map.keys(files), ", ")}")

    Store.update(repo, fn state ->
      from = "refs/heads/" <> Keyword.get(opts, :from, branch)
      parent = Map.get(state.refs, from) || raise ArgumentError, "no branch #{from} in #{repo}"
      %{tree: tree} = commit!(state.objects, parent)
      flat = state.objects |> flatten(tree) |> Map.new()
      {removed, present} = Enum.split_with(files, fn {_path, content} -> is_nil(content) end)

      for {path, nil} <- removed,
          not Map.has_key?(flat, path),
          do: raise(ArgumentError, "pathspec '#{path}' did not match any files")

      {objects, written} = write_files(state.objects, Map.new(present))
      flat = flat |> Map.drop(Enum.map(removed, &elem(&1, 0))) |> Map.merge(Map.new(written))
      {objects, new_tree} = put_tree_from_flat(objects, Map.to_list(flat))
      {objects, sha} = put_commit(objects, new_tree, [parent], ident, ident, message <> "\n")
      refs = Map.put(state.refs, "refs/heads/" <> branch, sha)
      {sha, %{state | objects: objects, refs: refs}}
    end)
  end

  defp commit_time(opts) do
    case Keyword.fetch(opts, :days_ago) do
      {:ok, days} -> System.os_time(:second) - days * 86_400
      :error -> System.os_time(:second)
    end
  end

  # Reading a revision --------------------------------------------------------------------------

  @impl true
  def resolve(repo, ref) do
    case rev_commit(state(repo), ref) do
      {:ok, sha} -> {:ok, sha}
      :error -> {:error, {:unknown_ref, ref}}
    end
  end

  @impl true
  def show(repo, rev, path) do
    case object_at(state(repo), rev, path) do
      {:ok, {:blob, content}} ->
        {:ok, content}

      :error ->
        {:error, :not_found}

      {:ok, other} ->
        raise Unsupported,
              "show of a #{other} at #{inspect(path)}: git prints a listing or a commit, not a file"
    end
  end

  @impl true
  def blob_size(repo, rev, path) do
    # Only a blob has a size here: a directory and a submodule are `:not_found`, as `Forge.Git.Cli`.
    case object_at(state(repo), rev, path) do
      {:ok, {:blob, content}} -> {:ok, byte_size(content)}
      _other -> {:error, :not_found}
    end
  end

  @impl true
  def exists?(repo, rev, path), do: match?({:ok, _}, object_at(state(repo), rev, path))

  @doc "`Forge.Git.Reader.read/3`: the content of a blob, and `:error` for anything else."
  @spec read_blob(String.t(), String.t(), String.t()) :: {:ok, String.t()} | :error
  def read_blob(repo, rev, path) do
    case object_at(state(repo), rev, path) do
      {:ok, {:blob, content}} -> {:ok, content}
      _other -> :error
    end
  end

  # `{:ok, {:blob, content}}`, `{:ok, :tree}`, `{:ok, :commit}` (a submodule), or `:error`.
  defp object_at(state, rev, path) do
    with {:ok, sha} <- rev_commit(state, rev),
         {:ok, {mode, object}} <- lookup(state.objects, commit!(state.objects, sha).tree, path) do
      case {mode, Map.get(state.objects, object)} do
        {"160000", _absent} -> {:ok, :commit}
        {_mode, {:blob, _} = blob} -> {:ok, blob}
        {_mode, {:tree, _}} -> {:ok, :tree}
        _missing -> :error
      end
    end
  end

  @impl true
  def ls_dir(repo, rev, dir) do
    state = state(repo)

    with {:ok, commit} <- commit_for(state, rev) do
      entries = list_entries(state.objects, commit.tree, dir)

      {:ok,
       Enum.map(entries, fn entry ->
         entry |> Map.put(:lfs, lfs_size(state.objects, entry)) |> Map.delete(:object)
       end)}
    end
  end

  @impl true
  def ls_paths(repo, rev, paths) do
    state = state(repo)

    with {:ok, commit} <- commit_for(state, rev) do
      Enum.each(paths, &refuse_glob!/1)

      entries =
        paths
        |> Enum.flat_map(&path_entries(state.objects, commit.tree, &1))
        |> Enum.uniq_by(& &1.path)
        |> Enum.sort_by(&tree_order_key/1)

      {:ok, entries}
    end
  end

  defp path_entries(objects, tree, path) do
    if String.ends_with?(path, "/"),
      do: list_entries(objects, tree, String.trim_trailing(path, "/")),
      else: single_entry(objects, tree, path)
  end

  # `git ls-tree` walks the trees in git's own order, which is not the order of the pathspecs.
  defp tree_order_key(%{path: path}), do: path

  @impl true
  def small_blobs(repo, shas) do
    state = state(repo)

    for sha <- shas,
        {:blob, content} <- [Map.get(state.objects, sha)],
        byte_size(content) < 1024,
        do: sha
  end

  defp list_entries(objects, root, dir) do
    case lookup(objects, root, String.trim_trailing(dir, "/")) do
      {:ok, {@tree_mode, sha}} ->
        {:tree, entries} = Map.fetch!(objects, sha)
        base = if dir == "", do: "", else: String.trim_trailing(dir, "/") <> "/"
        Enum.map(entries, &entry(objects, &1, base))

      _file_or_missing ->
        []
    end
  end

  defp single_entry(objects, root, path) do
    parent = Path.dirname(path)
    name = Path.basename(path)

    with {:ok, {@tree_mode, sha}} <-
           lookup(objects, root, if(parent == ".", do: "", else: parent)),
         {:tree, entries} <- Map.fetch!(objects, sha),
         {_mode, ^name, _sha} = found <- List.keyfind(entries, name, 1) do
      [entry(objects, found, if(parent == ".", do: "", else: parent <> "/"))]
    else
      _missing -> []
    end
  end

  defp entry(objects, {mode, name, sha}, base) do
    path = Forge.Git.printable_path(base <> name)

    %{
      name: Forge.Git.printable_path(name),
      path: path,
      kind: kind(mode),
      object: sha,
      bytes: if(match?({:blob, _}, Map.get(objects, sha)), do: blob_bytes(objects, sha))
    }
  end

  defp blob_bytes(objects, sha) do
    {:blob, content} = Map.fetch!(objects, sha)
    byte_size(content)
  end

  defp kind("120000"), do: :link
  defp kind(@tree_mode), do: :tree
  defp kind("160000"), do: :commit
  defp kind(_mode), do: :blob

  # The same window and the same rule as `Forge.Git.Cli`'s `mark_lfs/2`.
  defp lfs_size(objects, %{kind: :blob, bytes: bytes, object: sha})
       when is_integer(bytes) and bytes >= 100 and bytes < 1024 do
    {:blob, content} = Map.fetch!(objects, sha)

    case Pointer.parse(content) do
      {:ok, %{size: size}} -> size
      _not_a_pointer -> nil
    end
  end

  defp lfs_size(_objects, _entry), do: nil

  # Branch tips ----------------------------------------------------------------------------------

  @impl true
  def create_branch(repo, branch, rev) do
    Store.update(repo, fn state ->
      ref = "refs/heads/" <> branch

      cond do
        not valid_branch_name?(branch) ->
          {{:error, {128, "fatal: '#{branch}' is not a valid branch name\n"}}, state}

        Map.has_key?(state.refs, ref) ->
          {{:error, {128, "fatal: a branch named '#{branch}' already exists\n"}}, state}

        conflicts?(state.refs, ref) ->
          {{:error, {128, "fatal: cannot lock ref '#{ref}'\n"}}, state}

        true ->
          point_new_branch(state, ref, rev)
      end
    end)
  end

  defp point_new_branch(state, ref, rev) do
    case rev_commit(state, rev) do
      {:ok, sha} -> {:ok, %{state | refs: Map.put(state.refs, ref, sha)}}
      :error -> {{:error, {128, "fatal: not a valid object name: '#{rev}'\n"}}, state}
    end
  end

  @impl true
  def move_branch(repo, branch, new, old) do
    Store.update(repo, fn state ->
      ref = "refs/heads/" <> branch

      case rev_commit(state, new) do
        {:ok, new_sha} ->
          swap_branch(state, ref, new_sha, old)

        :error ->
          {{:error,
            {128, "fatal: #{ref}: cannot update the ref: not a valid object name '#{new}'\n"}},
           state}
      end
    end)
  end

  defp expected(_state, @zero), do: nil

  defp expected(state, old) do
    case rev_commit(state, old) do
      {:ok, sha} -> sha
      :error -> {:unknown, old}
    end
  end

  defp swap_branch(state, ref, new_sha, old) do
    current = Map.get(state.refs, ref)

    cond do
      current == new_sha ->
        {:ok, state}

      current == expected(state, old) ->
        {:ok, %{state | refs: Map.put(state.refs, ref, new_sha)}}

      true ->
        {{:error,
          {128, "fatal: cannot lock ref '#{ref}': is at #{current} but expected #{old}\n"}},
         state}
    end
  end

  @impl true
  def branch_exists?(repo, branch), do: Map.has_key?(state(repo).refs, "refs/heads/" <> branch)

  @impl true
  def delete_branch(repo, branch) do
    Store.update(repo, fn state ->
      {:ok, %{state | refs: Map.delete(state.refs, "refs/heads/" <> branch)}}
    end)
  end

  @impl true
  def branches(repo) do
    names =
      for {"refs/heads/" <> name, _sha} <- state(repo).refs, do: name

    {:ok, Enum.sort(names)}
  end

  @impl true
  def pin(repo, ref, rev) do
    Store.update(repo, fn state ->
      unless String.starts_with?(ref, "refs/"),
        do:
          raise(Unsupported, "a ref outside refs/ (git writes a file in the repository): #{ref}")

      case rev_commit(state, rev) do
        {:ok, sha} ->
          {:ok, %{state | refs: Map.put(state.refs, ref, sha)}}

        :error ->
          {{:error, {128, "fatal: #{ref}: cannot update the ref: not a valid object name\n"}},
           state}
      end
    end)
  end

  @impl true
  def reachable?(repo, rev) do
    state = state(repo)

    case rev_commit(state, rev) do
      {:ok, sha} ->
        Enum.any?(state.refs, fn {_ref, tip} ->
          MapSet.member?(ancestors(state.objects, tip), sha)
        end)

      :error ->
        false
    end
  end

  @impl true
  def push_internal(repo, refspec, opts) do
    Store.update(repo, fn state ->
      {force?, src, dst} = parse_refspec(refspec)
      push_ref(state, src, dst, force?, Keyword.get(opts, :lease))
    end)
  end

  defp push_ref(state, "", dst, _force?, _lease),
    do: {:ok, %{state | refs: Map.delete(state.refs, dst)}}

  defp push_ref(state, src, dst, force?, lease) do
    case rev_commit(state, src) do
      :error -> {{:error, {1, "error: src refspec #{src} does not match any\n"}}, state}
      {:ok, sha} -> push(state, dst, sha, Map.get(state.refs, dst), force?, lease)
    end
  end

  defp push(state, dst, sha, current, force?, lease) do
    leased? = leased?(state, lease, dst, current)

    fast_forward? = current == nil or MapSet.member?(ancestors(state.objects, sha), current)

    cond do
      leased? == false ->
        {{:error, {1, " ! [rejected] #{dst} (stale info)\n"}}, state}

      leased? == true or force? or fast_forward? ->
        {:ok, %{state | refs: Map.put(state.refs, dst, sha)}}

      true ->
        {{:error, {1, " ! [rejected] #{dst} (non-fast-forward)\n"}}, state}
    end
  end

  defp leased?(_state, nil, _dst, _current), do: nil

  defp leased?(state, {ref, expected}, dst, current),
    do: ref == dst and current == expected_sha(state, expected)

  defp expected_sha(state, rev) do
    case rev_commit(state, rev) do
      {:ok, sha} -> sha
      :error -> nil
    end
  end

  defp parse_refspec(refspec) do
    {force?, rest} =
      case refspec do
        "+" <> rest -> {true, rest}
        rest -> {false, rest}
      end

    case String.split(rest, ":") do
      [src, "refs/" <> _ = dst] -> {force?, src, dst}
      _other -> raise Unsupported, "push refspec #{inspect(refspec)}"
    end
  end

  # History -------------------------------------------------------------------------------------

  @impl true
  def ancestor?(repo, ancestor, descendant) do
    state = state(repo)

    with {:ok, a} <- rev_commit(state, ancestor),
         {:ok, d} <- rev_commit(state, descendant) do
      MapSet.member?(ancestors(state.objects, d), a)
    else
      :error -> false
    end
  end

  defp best_ancestors(state, common) do
    Enum.filter(common, fn candidate ->
      not Enum.any?(common, &(&1 != candidate and descends?(state, &1, candidate)))
    end)
  end

  defp descends?(state, commit, ancestor),
    do: MapSet.member?(ancestors(state.objects, commit), ancestor)

  @impl true
  def merge_base(repo, a, b) do
    state = state(repo)

    with {:ok, left} <- rev_commit(state, a) |> ok_or({:bad, a}),
         {:ok, right} <- rev_commit(state, b) |> ok_or({:bad, b}) do
      common =
        MapSet.intersection(ancestors(state.objects, left), ancestors(state.objects, right))

      case best_ancestors(state, common) do
        [sha] -> {:ok, sha}
        [] -> {:error, {1, ""}}
        _several -> raise Unsupported, "merge_base: several best common ancestors"
      end
    else
      {:error, {:bad, rev}} -> {:error, {128, "fatal: Not a valid object name #{rev}\n"}}
    end
  end

  @impl true
  def commits_since(repo, base, head) do
    with {:ok, commits} <- range(state(repo), base, head, false) do
      {:ok, Enum.map(commits, & &1.sha)}
    end
  end

  @impl true
  def log(repo, base, head, opts) do
    with {:ok, commits} <- range(state(repo), base, head, Keyword.get(opts, :first_parent, false)) do
      {:ok, Enum.map(commits, &summary/1)}
    end
  end

  @impl true
  def history(repo, ref, skip, limit, path) do
    state = state(repo)

    case rev_commit(state, ref) do
      :error ->
        {:error,
         {128,
          "fatal: ambiguous argument '#{ref}': unknown revision or path not in the working tree.\n"}}

      {:ok, tip} ->
        wanted = skip + limit + 1

        commits =
          state.objects
          |> chain(tip, MapSet.new())
          |> Stream.filter(&touches?(state.objects, &1, path))
          |> Enum.take(wanted)
          |> Enum.drop(skip)

        {:ok,
         %{
           commits: commits |> Enum.take(limit) |> Enum.map(&summary/1),
           more: length(commits) > limit
         }}
    end
  end

  @impl true
  def parent(repo, rev) do
    state = state(repo)

    with {:ok, sha} <- rev_commit(state, rev),
         [first | _] <- commit!(state.objects, sha).parents do
      {:ok, first}
    else
      _no_parent -> {:error, :no_parent}
    end
  end

  # Commits from `tip` in git's default order, which is by committer date with a commit's parents
  # queued behind it: a list sorted newest first that a new commit enters *after* the ones of its
  # own date (`commit_list_insert_by_date`), so equal dates leave in the order they were queued.
  # In a history with no merge that is parent after child; at a merge it is the dates that decide.
  # `hidden` are the commits not to walk into. The contract suite holds a merge's order against git.
  defp chain(objects, tip, hidden) do
    start = if MapSet.member?(hidden, tip), do: [], else: [{date_of(objects, tip), tip}]

    Stream.unfold({start, MapSet.new([tip])}, fn
      {[], _seen} ->
        nil

      {[{_date, sha} | rest], seen} ->
        commit = commit!(objects, sha)

        {queue, seen} =
          Enum.reduce(commit.parents, {rest, seen}, &queue_parent(&1, &2, objects, hidden))

        {Map.put(commit, :sha, sha), {queue, seen}}
    end)
  end

  defp queue_parent(parent, {queue, seen}, objects, hidden) do
    if MapSet.member?(seen, parent) or MapSet.member?(hidden, parent) do
      {queue, seen}
    else
      {insert_by_date(queue, {date_of(objects, parent), parent}), MapSet.put(seen, parent)}
    end
  end

  defp date_of(objects, sha), do: objects |> commit!(sha) |> Map.fetch!(:committer) |> elem(2)

  defp insert_by_date([{date, _} = first | rest], {new_date, _} = entry) when date >= new_date,
    do: [first | insert_by_date(rest, entry)]

  defp insert_by_date(queue, entry), do: [entry | queue]

  defp range(state, base, head, first_parent?) do
    with {:ok, base_sha} <- rev_commit(state, base) |> ok_or({:bad, base}),
         {:ok, head_sha} <- rev_commit(state, head) |> ok_or({:bad, head}) do
      hidden = ancestors(state.objects, base_sha)

      commits =
        if first_parent? do
          state.objects |> first_parent_chain(head_sha, hidden) |> Enum.to_list()
        else
          state.objects |> chain(head_sha, hidden) |> Enum.to_list()
        end

      {:ok, commits}
    else
      {:error, {:bad, rev}} ->
        {:error,
         {128,
          "fatal: ambiguous argument '#{rev}': unknown revision or path not in the working tree.\n"}}
    end
  end

  defp first_parent_chain(objects, tip, hidden) do
    Stream.unfold(tip, fn
      nil ->
        nil

      sha ->
        if MapSet.member?(hidden, sha) do
          nil
        else
          commit = commit!(objects, sha)
          {Map.put(commit, :sha, sha), List.first(commit.parents)}
        end
    end)
  end

  # Whether a commit is in the history of `path`: where its entry differs from its first parent's.
  defp touches?(_objects, _commit, nil), do: true

  # Git simplifies the history of a path at a merge by following only the parent it is the same as.
  defp touches?(_objects, %{parents: [_first, _second | _]}, path),
    do: raise(Unsupported, "the history of #{path} through a merge commit")

  defp touches?(objects, commit, path) do
    here = entry_at(objects, commit.tree, path)

    parent =
      case commit.parents do
        [] -> nil
        [first | _] -> entry_at(objects, commit!(objects, first).tree, path)
      end

    here != parent
  end

  defp entry_at(objects, tree, path) do
    case lookup(objects, tree, path) do
      {:ok, entry} -> entry
      :error -> nil
    end
  end

  defp summary(commit) do
    {name, _email, _time} = commit.author
    {_name, _email, time} = commit.committer

    %{
      sha: commit.sha,
      subject: ForgeCore.Document.printable(subject(commit.message)),
      author: ForgeCore.Document.printable(name),
      at: DateTime.from_unix!(time)
    }
  end

  # `%s`: the first paragraph, its lines joined by spaces.
  defp subject(message) do
    message
    |> String.split(~r/\n[ \t]*\n/, parts: 2)
    |> hd()
    |> String.split("\n", trim: true)
    |> Enum.map_join(" ", &String.trim/1)
  end

  # The repository's own configuration -----------------------------------------------------------

  # Kept lowercased: git reads the section and the variable of a key without regard to case, and a
  # subsection with capitals (which it keeps as written) is not one forge writes.
  @impl true
  def config_get(repo, key) do
    case Map.fetch(Map.get(state(repo), :config, %{}), String.downcase(key)) do
      {:ok, value} -> {:ok, value}
      :error -> :error
    end
  end

  @impl true
  def config_put(repo, key, value) do
    key = String.downcase(key)

    Store.update(repo, fn state ->
      config = Map.get(state, :config, %{})

      config =
        if is_nil(value), do: Map.delete(config, key), else: Map.put(config, key, value)

      {:ok, Map.put(state, :config, config)}
    end)
  end

  @impl true
  def config_list(repo, regexp) do
    regex = Regex.compile!(regexp, "i")

    for {key, value} <- Enum.sort(Map.get(state(repo), :config, %{})),
        key =~ regex,
        do: {key, value}
  end

  @impl true
  def config_remove_section(repo, section) do
    prefix = String.downcase(section) <> "."

    Store.update(repo, fn state ->
      config =
        state
        |> Map.get(:config, %{})
        |> Map.reject(fn {key, _} -> String.starts_with?(key, prefix) end)

      {:ok, Map.put(state, :config, config)}
    end)
  end

  # Merging -------------------------------------------------------------------------------------

  @platform {"forge", "forge@localhost"}

  # A three-way merge by whole files, the way git's is when no file changed on both sides. What it
  # cannot say the same way it refuses: a file changed on both sides (git may merge their lines), a
  # side that deleted a file and added another (git may pair them as a rename), a path that is a
  # file on one side and a directory on the other, histories with no or several merge bases.
  @impl true
  def merge_tree(repo, head, approved) do
    state = state(repo)

    with {:ok, ours} <- rev_commit(state, head) |> ok_or({:bad, head}),
         {:ok, theirs} <- rev_commit(state, approved) |> ok_or({:bad, approved}) do
      base = merge_base!(state, ours, theirs)
      flat = fn sha -> state.objects |> flatten(commit!(state.objects, sha).tree) |> Map.new() end
      {b, o, t} = {flat.(base), flat.(ours), flat.(theirs)}

      refuse_rename_pairs!(b, o)
      refuse_rename_pairs!(b, t)
      refuse_file_directory_clash!(Map.keys(b) ++ Map.keys(o) ++ Map.keys(t))

      {merged, conflicts} = merge_files(state.objects, b, o, t)

      case conflicts do
        [] -> {:ok, write_tree(repo, merged)}
        paths -> {:conflict, paths}
      end
    else
      {:error, {:bad, rev}} -> {:error, {128, "fatal: not something we can merge: #{rev}\n"}}
    end
  end

  defp merge_base!(state, ours, theirs) do
    common = MapSet.intersection(ancestors(state.objects, ours), ancestors(state.objects, theirs))

    case best_ancestors(state, common) do
      [sha] -> sha
      [] -> raise Unsupported, "merge_tree of histories with no common ancestor"
      _several -> raise Unsupported, "merge_tree with several best common ancestors"
    end
  end

  defp merge_files(objects, b, o, t) do
    paths = Enum.sort(Enum.uniq(Map.keys(b) ++ Map.keys(o) ++ Map.keys(t)))

    {merged, conflicts} =
      Enum.reduce(paths, {%{}, []}, fn path, {merged, conflicts} ->
        {base, ours, theirs} = {b[path], o[path], t[path]}

        cond do
          ours == theirs ->
            {keep(merged, path, ours), conflicts}

          base == ours ->
            {keep(merged, path, theirs), conflicts}

          base == theirs ->
            {keep(merged, path, ours), conflicts}

          base && ours && theirs ->
            merge_lines(objects, merged, conflicts, path, base, ours, theirs)

          true ->
            {merged, [path | conflicts]}
        end
      end)

    {merged, Enum.reverse(conflicts)}
  end

  # A file both sides changed: git merges the lines of the two (`Forge.Git.Memory.Merge3`). The
  # merged text is written as a blob by `write_tree/2`.
  defp merge_lines(
         objects,
         merged,
         conflicts,
         path,
         {mode, _} = base,
         {mode, _} = ours,
         {mode, _} = theirs
       ) do
    case Forge.Git.Memory.Merge3.merge(
           blob_text(objects, base),
           blob_text(objects, ours),
           blob_text(objects, theirs)
         ) do
      {:ok, text} -> {Map.put(merged, path, {mode, {:text, text}}), conflicts}
      :conflict -> {merged, [path | conflicts]}
    end
  end

  defp merge_lines(_objects, _merged, _conflicts, path, _base, _ours, _theirs),
    do: raise(Unsupported, "#{path}: a change of mode on a file both sides changed")

  defp keep(merged, _path, nil), do: merged
  defp keep(merged, path, entry), do: Map.put(merged, path, entry)

  defp refuse_rename_pairs!(base, side) do
    if Enum.any?(Map.keys(base), &(not Map.has_key?(side, &1))) and
         Enum.any?(Map.keys(side), &(not Map.has_key?(base, &1))),
       do:
         raise(
           Unsupported,
           "a side deleted a file and added another: git may pair them as a rename"
         )
  end

  defp refuse_file_directory_clash!(paths) do
    paths = Enum.uniq(paths)

    if Enum.any?(paths, fn path -> Enum.any?(paths, &String.starts_with?(&1, path <> "/")) end),
      do: raise(Unsupported, "a path that is a file on one side and a directory on the other")
  end

  defp write_tree(repo, merged) do
    Store.update(repo, fn state ->
      {objects, flat} =
        Enum.reduce(merged, {state.objects, []}, fn
          {path, {mode, {:text, text}}}, {objects, acc} ->
            {objects, sha} = put_blob(objects, text)
            {objects, [{path, {mode, sha}} | acc]}

          {path, entry}, {objects, acc} ->
            {objects, [{path, entry} | acc]}
        end)

      {objects, tree} = put_tree_from_flat(objects, flat)
      {tree, %{state | objects: objects}}
    end)
  end

  @impl true
  def commit_tree(repo, tree, parents, message, author) do
    {name, email} = author || @platform
    now = System.os_time(:second)
    {committer_name, committer_email} = @platform

    Store.update(repo, fn state ->
      known? =
        match?({:tree, _}, Map.get(state.objects, tree)) and
          Enum.all?(parents, &match?({:commit, _}, Map.get(state.objects, &1)))

      if known? do
        {objects, sha} =
          put_commit(
            state.objects,
            tree,
            parents,
            {name, email, now},
            {committer_name, committer_email, now},
            message
          )

        {{:ok, sha}, %{state | objects: objects}}
      else
        {{:error, {128, "fatal: not a valid object name\n"}}, state}
      end
    end)
  end

  # Changes between two commits -------------------------------------------------------------

  @impl true
  def diff(repo, base, head, paths, opts) do
    with {:ok, state, changes} <- changes(repo, base, head, renames?(opts)) do
      changes =
        for %{path: path} = change <- changes,
            paths == [] or Enum.any?(paths, &under?(path, &1)),
            do: %{
              change
              | old: with_content(state.objects, change.old),
                new: with_content(state.objects, change.new)
            }

      patch = Patch.render(changes)

      case Keyword.fetch(opts, :max_bytes) do
        {:ok, max} when byte_size(patch) > max -> {:error, {:too_large, max}}
        _within -> {:ok, patch}
      end
    end
  end

  defp renames?(opts), do: Keyword.get(opts, :renames, true)

  defp with_content(_objects, nil), do: nil

  defp with_content(objects, {mode, sha}) do
    {:blob, content} = Map.fetch!(objects, sha)
    {mode, sha, content}
  end

  @impl true
  def diff_stat(repo, base, head, opts) do
    with {:ok, state, changes} <- changes(repo, base, head, renames?(opts)) do
      {:ok, Enum.map(changes, &stat(state.objects, &1))}
    end
  end

  @impl true
  def hunks(repo, base, head, path) do
    with {:ok, state, changes} <- changes(repo, base, head, false) do
      hunks =
        for %{path: ^path, old: old, new: new} <- changes,
            old_text = blob_text(state.objects, old),
            new_text = blob_text(state.objects, new),
            not (binary?(old_text) or binary?(new_text)),
            %{i1: i1, del: del, i2: i2, ins: ins} <-
              Patch.edits(lines(old_text), lines(new_text)),
            do: hunk(i1, length(del), i2, length(ins))

      {:ok, hunks}
    end
  end

  # What `git diff -U0` writes: a run of none starts at the line *before* where it would be.
  defp hunk(i1, del, i2, ins),
    do: {if(del == 0, do: i1, else: i1 + 1), del, if(ins == 0, do: i2, else: i2 + 1), ins}

  @impl true
  def blob_lines(repo, rev, path, from, count) do
    case object_at(state(repo), rev, path) do
      {:ok, {:blob, content}} ->
        if binary?(content) do
          {:ok, %{lines: [], more: false, binary: true}}
        else
          all =
            content
            |> lines()
            |> Enum.map(&(&1 |> String.trim_trailing("\n") |> trim_cr() |> Forge.Git.cut_line()))

          window = all |> Enum.drop(from - 1) |> Enum.take(count)
          {:ok, %{lines: window, more: length(all) > from - 1 + count, binary: false}}
        end

      _other ->
        {:error, :not_found}
    end
  end

  defp trim_cr(line), do: String.replace_suffix(line, "\r", "")

  @impl true
  def changed_paths(repo, base, head, pathspec, opts) do
    Enum.each(pathspec, &refuse_glob!/1)

    with {:ok, _state, changes} <- changes(repo, base, head, renames?(opts)) do
      paths =
        for %{path: path} <- changes,
            pathspec == [] or Enum.any?(pathspec, &under?(path, &1)),
            do: Forge.Git.printable_path(path)

      {:ok, paths}
    end
  end

  @impl true
  def lfs_changes(repo, base, head) do
    # Read without renames, as `Forge.Git.Cli.lfs_changes/3` is (`diff --raw --no-renames`).
    with {:ok, state, changes} <- changes(repo, base, head, false) do
      found =
        for %{path: path, old: old, new: new} <- changes,
            sides = {pointer_size(state.objects, old), pointer_size(state.objects, new)},
            sides != {nil, nil},
            into: %{},
            do: {Forge.Git.printable_path(path), sides}

      {:ok, found}
    end
  end

  defp pointer_size(_objects, nil), do: nil

  defp pointer_size(objects, {_mode, sha}) do
    case Map.get(objects, sha) do
      {:blob, content} when byte_size(content) < 1024 ->
        case Pointer.parse(content) do
          {:ok, %{size: size}} -> size
          _not_a_pointer -> nil
        end

      _other ->
        nil
    end
  end

  defp stat(objects, %{path: path, old: old, new: new}) do
    old_text = blob_text(objects, old)
    new_text = blob_text(objects, new)

    if binary?(old_text) or binary?(new_text) do
      {Forge.Git.printable_path(path), :binary, :binary}
    else
      edits = Patch.script(lines(old_text), lines(new_text))
      added = for {:ins, lines} <- edits, reduce: 0, do: (acc -> acc + length(lines))
      removed = for {:del, lines} <- edits, reduce: 0, do: (acc -> acc + length(lines))
      {Forge.Git.printable_path(path), added, removed}
    end
  end

  defp blob_text(_objects, nil), do: ""

  defp blob_text(objects, {_mode, sha}) do
    {:blob, content} = Map.fetch!(objects, sha)
    content
  end

  # git calls a file binary by a NUL in its first 8000 bytes.
  defp binary?(text),
    do: text |> binary_part(0, min(byte_size(text), 8000)) |> :binary.match(<<0>>) != :nomatch

  defp lines(""), do: []
  defp lines(text), do: Regex.split(~r/(?<=\n)/, text, trim: true)

  # `[%{path, old, new}]` in git's order, each side `{mode, blob sha}` or nil. A change set with a
  # deletion and an addition is refused: git may pair them as a rename, by a similarity this does
  # not measure. A `.gitattributes` anywhere is refused: it can change what a diff says.
  defp changes(repo, base, head, renames?) do
    state = state(repo)

    with {:ok, base_sha} <- rev_commit(state, base) |> ok_or({:bad, base}),
         {:ok, head_sha} <- rev_commit(state, head) |> ok_or({:bad, head}) do
      old = state.objects |> flatten(commit!(state.objects, base_sha).tree) |> Map.new()
      new = state.objects |> flatten(commit!(state.objects, head_sha).tree) |> Map.new()

      if Enum.any?(Map.keys(old) ++ Map.keys(new), &(Path.basename(&1) == ".gitattributes")) do
        raise Unsupported, "a tree with a .gitattributes: it can change what a diff says"
      end

      changes =
        (Map.keys(old) ++ Map.keys(new))
        |> Enum.uniq()
        |> Enum.sort()
        |> Enum.map(&%{path: &1, old: Map.get(old, &1), new: Map.get(new, &1)})
        |> Enum.reject(&(&1.old == &1.new))

      if renames? and Enum.any?(changes, &is_nil(&1.new)) and Enum.any?(changes, &is_nil(&1.old)) do
        raise Unsupported,
              "a deletion and an addition in one change: git may pair them as a rename"
      end

      {:ok, state, changes}
    else
      {:error, {:bad, rev}} ->
        {:error,
         {128,
          "fatal: ambiguous argument '#{rev}': unknown revision or path not in the working tree.\n"}}
    end
  end

  # A pathspec without a glob matches a path that is it, or is inside it.
  defp under?(path, spec) do
    spec = String.trim_trailing(spec, "/")
    path == spec or String.starts_with?(path, spec <> "/")
  end

  defp refuse_glob!(path) do
    if String.contains?(path, ["*", "?", "[", "\\"]) or String.starts_with?(path, ":"),
      do: raise(Unsupported, "a glob or a magic pathspec: #{inspect(path)}")
  end

  # Revisions -----------------------------------------------------------------------------------

  defp rev_commit(state, rev) when is_binary(rev) do
    rev = String.replace_suffix(rev, "^{commit}", "")

    case Regex.run(~r/^(.+?)((?:[\^~]\d*)*)$/, rev) do
      [_all, base, ops] -> rev_walk(state, rev, base, ops)
      nil -> :error
    end
  end

  defp rev_commit(_state, _rev), do: :error

  defp rev_walk(state, rev, base, ops) do
    if String.contains?(rev, ["@{", ":", "..", " ", "*", "?", "[", "\\"]) do
      if String.contains?(rev, "@{"),
        do: raise(Unsupported, "a reflog in a rev: #{inspect(rev)}"),
        else: :error
    else
      with {:ok, sha} <- base_commit(state, base) do
        apply_ops(state, sha, Regex.scan(~r/[\^~]\d*/, ops))
      end
    end
  end

  defp apply_ops(_state, sha, []), do: {:ok, sha}

  defp apply_ops(state, sha, [[op] | rest]) do
    case op do
      "^0" ->
        apply_ops(state, sha, rest)

      "^" <> n when n in ["", "1"] ->
        step(state, sha, 1, rest)

      "^" <> n ->
        case Enum.at(commit!(state.objects, sha).parents, String.to_integer(n) - 1) do
          nil -> :error
          parent -> apply_ops(state, parent, rest)
        end

      "~" <> n ->
        step(state, sha, if(n == "", do: 1, else: String.to_integer(n)), rest)
    end
  end

  # `count` first parents up from `sha`, then the operators that are left.
  defp step(state, sha, 0, rest), do: apply_ops(state, sha, rest)

  defp step(state, sha, count, rest) do
    case commit!(state.objects, sha).parents do
      [first | _] -> step(state, first, count - 1, rest)
      [] -> :error
    end
  end

  defp base_commit(state, base) do
    if Regex.match?(~r/^[0-9a-f]{40}$/, base) do
      if match?({:commit, _}, Map.get(state.objects, base)), do: {:ok, base}, else: :error
    else
      named_commit(state, base)
    end
  end

  defp named_commit(state, base) do
    candidates =
      if base == "HEAD",
        do: [state.head],
        else: [base, "refs/" <> base, "refs/tags/" <> base, "refs/heads/" <> base]

    case Enum.find_value(candidates, &Map.get(state.refs, &1)) do
      nil -> unknown_name(base)
      sha -> {:ok, sha}
    end
  end

  defp unknown_name(base) do
    if Regex.match?(~r/^[0-9a-f]{4,39}$/, base),
      do: raise(Unsupported, "an abbreviated sha: #{base}"),
      else: :error
  end

  defp commit_for(state, rev) do
    case rev_commit(state, rev) do
      {:ok, sha} -> {:ok, commit!(state.objects, sha)}
      :error -> {:error, {128, "fatal: Not a valid object name #{rev}\n"}}
    end
  end

  defp ancestors(objects, tip), do: ancestors(objects, [tip], MapSet.new())
  defp ancestors(_objects, [], seen), do: seen

  defp ancestors(objects, [sha | rest], seen) do
    if MapSet.member?(seen, sha) do
      ancestors(objects, rest, seen)
    else
      ancestors(objects, commit!(objects, sha).parents ++ rest, MapSet.put(seen, sha))
    end
  end

  # a ref `a` and a ref `a/b` cannot both exist
  defp conflicts?(refs, ref) do
    Enum.any?(Map.keys(refs), fn other ->
      String.starts_with?(other, ref <> "/") or String.starts_with?(ref, other <> "/")
    end)
  end

  defp ok_or({:ok, value}, _error), do: {:ok, value}
  defp ok_or(:error, error), do: {:error, error}

  # Objects -------------------------------------------------------------------------------------

  defp new_state(head), do: %{objects: %{}, refs: %{}, head: head}

  defp state(repo) do
    Store.get(repo) || raise Unsupported, "no repository in memory at #{repo}"
  end

  defp commit!(objects, sha) do
    {:commit, commit} = Map.fetch!(objects, sha)
    commit
  end

  defp hash(type, body) do
    :sha
    |> :crypto.hash([type, " ", Integer.to_string(IO.iodata_length(body)), 0, body])
    |> Base.encode16(case: :lower)
  end

  defp put_blob(objects, content) do
    sha = hash("blob", content)
    {Map.put_new(objects, sha, {:blob, content}), sha}
  end

  # `entries` are `{mode, name, sha}` in git's order.
  defp put_tree(objects, entries) do
    body =
      Enum.map(entries, fn {mode, name, sha} ->
        [mode, " ", name, 0, Base.decode16!(sha, case: :lower)]
      end)

    sha = hash("tree", body)
    {Map.put_new(objects, sha, {:tree, entries}), sha}
  end

  defp put_commit(objects, tree, parents, {_, _, _} = author, {_, _, _} = committer, message) do
    body =
      [
        "tree #{tree}\n",
        Enum.map(parents, &"parent #{&1}\n"),
        "author #{ident(author)}\n",
        "committer #{ident(committer)}\n\n",
        message
      ]

    sha = hash("commit", body)

    commit = %{
      tree: tree,
      parents: parents,
      author: author,
      committer: committer,
      message: message
    }

    {Map.put_new(objects, sha, {:commit, commit}), sha}
  end

  defp ident({name, email, time}), do: "#{name} <#{email}> #{time} +0000"

  # `%{path => content}` as blobs: `[{path, {"100644", sha}}]`.
  defp write_files(objects, files) do
    Enum.reduce(files, {objects, []}, fn {path, content}, {objects, acc} ->
      {objects, sha} = put_blob(objects, content)
      {objects, [{path, {"100644", sha}} | acc]}
    end)
  end

  defp put_tree_from_flat(objects, flat) do
    {leaves, dirs} =
      Enum.reduce(flat, {[], %{}}, fn {path, {mode, sha}}, {leaves, dirs} ->
        case String.split(path, "/", parts: 2) do
          [name] ->
            {[{mode, name, sha} | leaves], dirs}

          [dir, rest] ->
            {leaves, Map.update(dirs, dir, [{rest, {mode, sha}}], &[{rest, {mode, sha}} | &1])}
        end
      end)

    {objects, subtrees} =
      Enum.reduce(dirs, {objects, []}, fn {name, sub}, {objects, acc} ->
        {objects, sha} = put_tree_from_flat(objects, sub)
        {objects, [{@tree_mode, name, sha} | acc]}
      end)

    entries =
      Enum.sort_by(leaves ++ subtrees, fn
        {@tree_mode, name, _sha} -> name <> "/"
        {_mode, name, _sha} -> name
      end)

    put_tree(objects, entries)
  end

  # `[{path, {mode, sha}}]` for every file under a tree, in git's order.
  defp flatten(objects, tree, prefix \\ "") do
    {:tree, entries} = Map.fetch!(objects, tree)

    Enum.flat_map(entries, fn
      {@tree_mode, name, sha} -> flatten(objects, sha, prefix <> name <> "/")
      {mode, name, sha} -> [{prefix <> name, {mode, sha}}]
    end)
  end

  # `{:ok, {mode, sha}}` for the entry at `path`; the root is the tree itself.
  defp lookup(_objects, tree, ""), do: {:ok, {@tree_mode, tree}}

  defp lookup(objects, tree, path) do
    segments = String.split(path, "/")

    if Enum.any?(segments, &(&1 in ["", ".", ".."])),
      do: raise(Unsupported, "a path with an empty, . or .. segment: #{inspect(path)}")

    walk(objects, {@tree_mode, tree}, segments)
  end

  defp walk(_objects, entry, []), do: {:ok, entry}

  defp walk(objects, {@tree_mode, tree}, [name | rest]) do
    {:tree, entries} = Map.fetch!(objects, tree)

    case List.keyfind(entries, name, 1) do
      {mode, ^name, sha} -> walk(objects, {mode, sha}, rest)
      nil -> :error
    end
  end

  defp walk(_objects, _file, _rest), do: :error
end
