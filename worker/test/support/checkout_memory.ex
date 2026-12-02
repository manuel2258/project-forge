defmodule ForgeWorker.Checkout.Memory do
  @moduledoc """
  A `ForgeWorker.Checkout` that starts no process but its store: the fake of the checkout seam, with
  the contract `ForgeWorker.CheckoutContract` that `Checkout.Git` is held to as well
  (`docs/design/testing.md` § Seams).

  **The remote repositories are a store the test owns** (an `Agent`, found through the overlay:
  `install/0`): a URL names a repository, which holds branches (and the refs a push keeps work under)
  that name commits, and a commit is its parents, its message and its whole tree, with an id that is
  a SHA-1 of those, forty hex digits as git's are. **A worktree is plain files**, and the checkout's
  own state — the commit it is on, the lease, what it has fetched, its origin — is one term file in
  `<dir>/.git/`, so a volume snapshot carries it as it carries a real `.git`. The token is written
  nowhere in it.

  What it does: a cold `ensure` checks out the branch; a refresh fetches, resets the tree to the
  branch and removes what is untracked (`clean:`) unless it is resuming, keeps ignored files, and
  keeps a resumed run's lease; `squash` stages the tree as `add -A` would onto `base` and commits
  it, or says there was nothing; `lease`, `adopt`, `push` with `--force-with-lease` and the work kept
  under `refs/forge/kept/<job>` when the branch moved; `detach`, `head`, `rev`, `ignored`, `remote`.

  **It raises `Unsupported`** for what it cannot be faithful to, so that such a test stays end to
  end: Git LFS in a tree being pushed, a squash that keeps a merge (`keep:`), and a `.gitignore`
  beyond plain names (`dir/`, `name`, `/name` and `*.ext`). Anything whose answer is git's or
  curl's own words — a refused credential, an unreachable platform — is a test of git.
  """

  @behaviour ForgeWorker.Checkout

  defmodule Unsupported do
    defexception [:why]
    def message(%{why: why}), do: "the in-memory checkout cannot stand in for #{why}"
  end

  @state ".git/forge-memory.term"

  ## The store, and what the fixtures do to it ----------------------------------------------------

  @doc "Starts the store for the calling test and makes this the checkout in force for it."
  @spec install() :: pid()
  def install do
    store =
      ExUnit.Callbacks.start_supervised!(
        Supervisor.child_spec({Agent, fn -> %{remotes: %{}, commits: %{}, n: 0} end},
          id: :checkout_store
        )
      )

    ForgeTest.Config.put(:forge_worker, :checkout_store, store)
    ForgeTest.Config.put(:forge_worker, :checkout, __MODULE__)
    store
  end

  defp store, do: ForgeWorker.Config.get_env(:checkout_store)

  @doc "A remote repository holding `files` on each of `branches`; its URL."
  @spec new_remote(%{String.t() => String.t()}, [String.t()]) :: String.t()
  def new_remote(files, branches) do
    Agent.get_and_update(store(), fn state ->
      url = "memory://remote-#{state.n}"
      {id, state} = commit(state, [], files, "initial")
      refs = Map.new(branches, &{"refs/heads/" <> &1, id})
      {url, %{state | n: state.n + 1, remotes: Map.put(state.remotes, url, refs)}}
    end)
  end

  @doc "Commits `files` (a path to nil deletes it) onto `branch` of the remote; the new commit."
  @spec commit_to(String.t(), String.t(), map(), String.t()) :: String.t()
  def commit_to(url, branch, files, message) do
    Agent.get_and_update(store(), fn state ->
      ref = "refs/heads/" <> branch
      parent = state.remotes[url][ref]
      tree = apply_changes(state.commits[parent].tree, files)
      {id, state} = commit(state, [parent], tree, message)
      {id, put_in(state, [:remotes, url, ref], id)}
    end)
  end

  @doc "A new branch `name` of the remote, at the head of `from`; what `git branch name from` does."
  @spec branch(String.t(), String.t(), String.t()) :: :ok
  def branch(url, name, from) do
    Agent.update(store(), fn state ->
      put_in(
        state,
        [:remotes, url, "refs/heads/" <> name],
        state.remotes[url]["refs/heads/" <> from]
      )
    end)
  end

  @doc "What the remote holds at the ref (`refs/heads/x`, `refs/forge/kept/j`), or nil."
  @spec remote_ref(String.t(), String.t()) :: String.t() | nil
  def remote_ref(url, ref), do: Agent.get(store(), &get_in(&1, [:remotes, url, ref]))

  @doc "The content of `path` at the remote's `branch`, or nil."
  @spec remote_file(String.t(), String.t(), String.t()) :: binary() | nil
  def remote_file(url, branch, path) do
    Agent.get(store(), fn state ->
      with id when is_binary(id) <- get_in(state, [:remotes, url, "refs/heads/" <> branch]) do
        state.commits[id].tree[path]
      end
    end)
  end

  @doc "What an agent that ran `git push` itself does: the remote branch is the checkout's HEAD."
  @spec push_head(String.t(), String.t()) :: :ok
  def push_head(dir, branch) do
    local = read!(dir)

    Agent.update(store(), fn state ->
      put_in(state, [:remotes, local.url, "refs/heads/" <> branch], local.head)
    end)
  end

  defp commit(state, parents, tree, message) do
    id =
      :crypto.hash(:sha, :erlang.term_to_binary({parents, Enum.sort(tree), message}))
      |> Base.encode16(case: :lower)

    {id,
     put_in(state, [:commits, id], %{parents: parents, tree: Map.new(tree), message: message})}
  end

  defp apply_changes(tree, files) do
    Enum.reduce(files, tree, fn
      {path, nil}, acc -> Map.delete(acc, path)
      {path, content}, acc -> Map.put(acc, path, content)
    end)
  end

  defp commit_of(id), do: Agent.get(store(), &Map.get(&1.commits, id))

  defp remote_head(url, branch), do: remote_ref(url, "refs/heads/" <> branch)

  ## The checkout ---------------------------------------------------------------------------------

  @impl ForgeWorker.Checkout
  def ensure(opts) do
    dir = Keyword.fetch!(opts, :dir)

    if File.dir?(Path.join(dir, ".git")), do: refresh(dir, opts), else: clone(dir, opts)
  end

  defp clone(dir, opts) do
    url = Keyword.fetch!(opts, :url)
    branch = Keyword.fetch!(opts, :branch)

    with :ok <- empty?(dir),
         {:ok, id} <- fetch_branch(url, branch) do
      File.mkdir_p!(dir)
      write_tree(dir, commit_of(id).tree)

      write!(dir, %{
        url: url,
        branch: branch,
        head: id,
        lease: %{branch => id},
        tracking: %{("refs/remotes/origin/" <> branch) => id}
      })

      fetch_default(dir, opts)
    end
  end

  defp empty?(dir) do
    case File.ls(dir) do
      {:ok, [_ | _]} ->
        {:error, {128, "fatal: destination path '#{dir}' is not an empty directory"}}

      _empty_or_missing ->
        :ok
    end
  end

  defp fetch_branch(url, branch) do
    case Agent.get(store(), &Map.fetch(&1.remotes, url)) do
      :error ->
        {:error, {128, "fatal: repository '#{url}' does not exist"}}

      {:ok, refs} ->
        case refs["refs/heads/" <> branch] do
          nil -> {:error, {128, "fatal: Remote branch #{branch} not found in upstream origin"}}
          id -> {:ok, id}
        end
    end
  end

  defp refresh(dir, opts) do
    branch = Keyword.fetch!(opts, :branch)
    local = read!(dir)
    resume? = Keyword.get(opts, :resume, false)

    with {:ok, id} <- fetch_branch(local.url, branch) do
      local = put_in(local, [:tracking, "refs/remotes/origin/" <> branch], id)

      local =
        if resume? do
          local
        else
          reset_hard(dir, local, id, Keyword.get(opts, :clean, true))
          %{local | head: id, branch: branch}
        end

      local =
        if resume? and Map.has_key?(local.lease, branch),
          do: local,
          else: put_in(local, [:lease, branch], id)

      write!(dir, local)
      fetch_default(dir, opts)
    end
  end

  defp fetch_default(dir, opts) do
    case Keyword.get(opts, :default) do
      nil ->
        :ok

      default ->
        local = read!(dir)

        with true <- branch_name?(default) or {:error, {:not_a_branch, default}},
             {:ok, id} <- fetch_branch(local.url, default) do
          write!(dir, put_in(local, [:tracking, "refs/remotes/origin/" <> default], id))
        end
    end
  end

  defp branch_name?(name),
    do: Regex.match?(~r{^[A-Za-z0-9][A-Za-z0-9._/-]*$}, name) and not String.contains?(name, "..")

  # `checkout -f -B branch FETCH_HEAD`, `reset --hard`, and `clean -fd` when asked: the tree is the
  # commit's, what git tracked and the commit no longer has is gone, and what is untracked goes too
  # unless it is ignored.
  defp reset_hard(dir, local, id, clean?) do
    tree = commit_of(id).tree
    old = commit_of(local.head).tree
    for path <- Map.keys(old), not Map.has_key?(tree, path), do: File.rm(Path.join(dir, path))
    write_tree(dir, tree)

    # After the checkout, so that it is the new tree's `.gitignore` that says what is ignored.
    if clean? do
      for {path, _} <- on_disk(dir), not Map.has_key?(tree, path), not ignored?(dir, path) do
        File.rm(Path.join(dir, path))
      end
    end

    prune_empty(dir)
  end

  @impl ForgeWorker.Checkout
  def remote(dir, url, _as) do
    with {:ok, local} <- read(dir), do: write!(dir, %{local | url: url})
  end

  @impl ForgeWorker.Checkout
  def lease(dir, branch, _as) do
    with {:ok, local} <- read(dir) do
      case local.lease[branch] || local.tracking["refs/remotes/origin/" <> branch] do
        nil -> {:error, {128, "fatal: Needed a single revision"}}
        id -> {:ok, id}
      end
    end
  end

  @impl ForgeWorker.Checkout
  def head(dir, as), do: rev(dir, "HEAD", as)

  @impl ForgeWorker.Checkout
  def rev(dir, ref, _as) do
    local = read!(dir)

    found =
      case ref do
        "HEAD" -> local.head
        "refs/remotes/" <> _ -> local.tracking[ref]
        "origin/" <> _ -> local.tracking["refs/remotes/" <> ref]
        <<_::binary-size(40)>> -> if commit_of(ref), do: ref
        _other -> nil
      end

    if found, do: {:ok, found}, else: {:error, {128, "fatal: ambiguous argument '#{ref}'"}}
  end

  @impl ForgeWorker.Checkout
  def squash(dir, base, message, _as, opts \\ []) do
    if Keyword.get(opts, :keep), do: raise(Unsupported, why: "a squash that keeps a merge")

    local = read!(dir)

    with %{tree: base_tree} <- commit_of(base) || {:error, {128, "fatal: bad revision"}} do
      staged = stage(dir, commit_of(local.head).tree)
      commit_staged(dir, local, {base, base_tree}, staged, message)
    end
  end

  defp commit_staged(dir, local, {base, base_tree}, base_tree, _message) do
    write!(dir, %{local | head: base})
    {:ok, false}
  end

  defp commit_staged(dir, local, {base, _base_tree}, staged, message) do
    id = Agent.get_and_update(store(), fn state -> commit(state, [base], staged, message) end)
    write!(dir, %{local | head: id})
    {:ok, true}
  end

  # `add -A`: every file there is, but an untracked one that is ignored.
  defp stage(dir, tracked) do
    for {path, content} <- on_disk(dir),
        Map.has_key?(tracked, path) or not ignored?(dir, path),
        into: %{},
        do: {path, content}
  end

  @impl ForgeWorker.Checkout
  def adopt(opts) do
    dir = Keyword.fetch!(opts, :dir)
    branch = Keyword.fetch!(opts, :branch)
    local = read!(dir)

    with {:ok, lease} <- lease(dir, branch, nil) do
      remote = remote_head(local.url, branch)

      if is_binary(remote) and remote != lease and ancestor?(remote, local.head) and
           ancestor?(lease, remote) do
        write!(dir, put_in(local, [:lease, branch], remote))
        {:ok, remote}
      else
        {:ok, lease}
      end
    end
  end

  @impl ForgeWorker.Checkout
  def push(opts) do
    dir = Keyword.fetch!(opts, :dir)
    branch = Keyword.fetch!(opts, :branch)
    local = read!(dir)

    if lfs?(dir), do: raise(Unsupported, why: "Git LFS")

    with {:ok, lease} <- lease(dir, branch, nil) do
      head = local.head
      ref = "refs/heads/" <> branch
      remote = remote_head(local.url, branch)

      if remote == lease or remote == head do
        Agent.update(store(), &put_in(&1, [:remotes, local.url, ref], head))
        write!(dir, put_in(local, [:lease, branch], head))
        :ok
      else
        keep(dir, local, {lease, head, remote}, Keyword.get(opts, :job_id))
      end
    end
  end

  defp keep(_dir, local, {lease, head, remote}, job_id) do
    if is_binary(job_id) and Regex.match?(~r/\A[0-9A-Za-z-]+\z/, job_id) do
      Agent.update(
        store(),
        &put_in(&1, [:remotes, local.url, "refs/forge/kept/" <> job_id], head)
      )

      {:moved, %{"lease" => lease, "kept" => head, "remote" => remote}}
    else
      {:error, {:not_a_job, job_id}}
    end
  end

  defp lfs?(dir) do
    path = Path.join(dir, ".gitattributes")
    File.exists?(path) and File.read!(path) =~ "filter=lfs"
  end

  @impl ForgeWorker.Checkout
  def detach(dir, sha, _opts) do
    local = read!(dir)

    cond do
      not Regex.match?(~r/\A[0-9a-f]{40}\z/, sha) ->
        {:error, {:not_a_commit, sha}}

      not known?(local, sha) ->
        {:error, {128, "fatal: reference is not a tree: #{sha}"}}

      true ->
        tree = commit_of(sha).tree
        old = commit_of(local.head).tree
        for path <- Map.keys(old), not Map.has_key?(tree, path), do: File.rm(Path.join(dir, path))
        write_tree(dir, tree)
        prune_empty(dir)
        write!(dir, %{local | head: sha})
        :ok
    end
  end

  # What the checkout has: a commit under a ref it holds, or one of their ancestors.
  defp known?(local, sha) do
    held = [local.head | Map.values(local.lease) ++ Map.values(local.tracking)]
    Enum.any?(held, &ancestor?(sha, &1))
  end

  defp ancestor?(candidate, of) do
    cond do
      candidate == of -> true
      is_nil(commit_of(of)) -> false
      true -> Enum.any?(commit_of(of).parents, &ancestor?(candidate, &1))
    end
  end

  @impl ForgeWorker.Checkout
  def ignored(dir, _as) do
    tracked = commit_of(read!(dir).head).tree

    entries =
      for {path, _} <- on_disk(dir),
          not Map.has_key?(tracked, path),
          entry = ignored_entry(dir, path),
          uniq: true,
          do: entry

    {:ok, Enum.sort(entries)}
  end

  ## The tree -------------------------------------------------------------------------------------

  defp on_disk(dir) do
    dir
    |> Path.join("**")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&Path.relative_to(&1, dir))
    |> Enum.reject(&(&1 == ".git" or String.starts_with?(&1, ".git/")))
    |> Map.new(&{&1, File.read!(Path.join(dir, &1))})
  end

  defp write_tree(dir, tree) do
    for {path, content} <- tree do
      full = Path.join(dir, path)
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, content)
    end
  end

  # `git clean -fd` and a checkout take the directories a tree no longer has with its files.
  defp prune_empty(dir) do
    dir
    |> Path.join("**")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&File.dir?/1)
    |> Enum.reject(&String.contains?(&1, "/.git"))
    |> Enum.sort_by(&(-String.length(&1)))
    |> Enum.each(&File.rmdir/1)
  end

  ## `.gitignore`: plain names only ---------------------------------------------------------------

  defp rules(dir) do
    case File.read(Path.join(dir, ".gitignore")) do
      {:ok, text} ->
        text |> String.split("\n", trim: true) |> Enum.reject(&comment?/1) |> Enum.map(&rule!/1)

      {:error, _} ->
        []
    end
  end

  defp comment?(line), do: String.starts_with?(line, "#") or String.trim(line) == ""

  defp rule!("!" <> _ = line), do: unsupported_ignore!(line)

  defp rule!(line) do
    {anchored?, rest} =
      if String.starts_with?(line, "/"),
        do: {true, String.trim_leading(line, "/")},
        else: {false, line}

    {dir_only?, name} =
      if String.ends_with?(rest, "/"),
        do: {true, String.trim_trailing(rest, "/")},
        else: {false, rest}

    cond do
      name == "" or String.contains?(name, ["/", "**", "[", "?", "\\"]) ->
        unsupported_ignore!(line)

      String.starts_with?(name, "*.") and not String.contains?(String.slice(name, 1..-1//1), "*") ->
        {:suffix, String.slice(name, 1..-1//1), anchored?, dir_only?}

      String.contains?(name, "*") ->
        unsupported_ignore!(line)

      true ->
        {:name, name, anchored?, dir_only?}
    end
  end

  defp unsupported_ignore!(line),
    do:
      raise(Unsupported,
        why: "a `.gitignore` line `#{line}` (only `dir/`, `name`, `/name` and `*.ext`)"
      )

  # The first segment of `path` the rules ignore: its index, and whether the match was a directory.
  defp ignored_at(dir, path) do
    segments = String.split(path, "/")
    last = length(segments) - 1
    rules = rules(dir)

    Enum.find_value(Enum.with_index(segments), fn {segment, index} ->
      directory? = index < last

      if Enum.any?(rules, &matches?(&1, segment, index, directory?)),
        do: {index, directory?}
    end)
  end

  defp matches?({kind, text, anchored?, dir_only?}, segment, index, directory?) do
    (not anchored? or index == 0) and (directory? or not dir_only?) and
      case kind do
        :name -> segment == text
        :suffix -> String.ends_with?(segment, text)
      end
  end

  defp ignored?(dir, path), do: ignored_at(dir, path) != nil

  defp ignored_entry(dir, path) do
    case ignored_at(dir, path) do
      nil -> nil
      {index, true} -> {path |> String.split("/") |> Enum.take(index + 1) |> Enum.join("/"), :dir}
      {_index, false} -> {path, :file}
    end
  end

  ## The checkout's own state ---------------------------------------------------------------------

  defp read!(dir), do: dir |> Path.join(@state) |> File.read!() |> :erlang.binary_to_term()

  # A directory that is not a checkout says so as git does, for the calls a caller makes on a tree it
  # does not know is one (a volume left by something else).
  defp read(dir) do
    case File.read(Path.join(dir, @state)) do
      {:ok, binary} ->
        {:ok, :erlang.binary_to_term(binary)}

      {:error, _} ->
        {:error, {128, "fatal: not a git repository (or any of the parent directories): .git"}}
    end
  end

  defp write!(dir, local) do
    path = Path.join(dir, @state)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, :erlang.term_to_binary(local))
  end
end
