defmodule Forge.Git.Cli do
  @moduledoc """
  The platform's git operations, as thin calls to the git CLI: the real implementation of
  `Forge.Git.Backend`, and the one a release has. Callers use the facade, `Forge.Git`.
  Repositories are bare and owned by the platform; jobs work in worktrees checked out from them.
  Every function returns `{:ok, value}` or `{:error, reason}` and never raises on git failures.
  """

  @behaviour Forge.Git.Backend

  @type repo :: String.t()
  @type sha :: String.t()

  @doc """
  Creates a bare repository at `path` unless one exists.

  It installs no hooks. There is exactly one `pre-receive` in this product — the generated one
  in `Forge.Git.Hooks`, which `Projects.register/2` installs on the next line and `ensure_hooks/0`
  re-asserts at boot — and a second implementation here was a weaker copy of a security control:
  it checked only the ref scope, with no default-branch guard, no internal marker and no delete
  guard. Nothing served it, because registration overwrote it immediately. A hostile review
  still called it out, and rightly: two implementations of a rule is one waiting to be picked up
  by a refactor as though it were the rule.
  """
  @spec init_bare(String.t()) :: :ok | {:error, term()}
  def init_bare(path) do
    if File.exists?(Path.join(path, "HEAD")) do
      :ok
    else
      File.mkdir_p!(path)

      with {:ok, _output} <- run(path, ["init", "--bare", "--quiet"]), do: :ok
    end
  end

  @doc """
  A new project's repository at `path`: a bare repository, the hooks and the repository
  configuration they read (`Forge.Git.Hooks.install/2`), and the default branch with its first
  commit. What `Forge.Projects.register/2` does, as one question.
  """
  @spec create_repository(String.t(), Forge.Projects.Project.t()) :: :ok | {:error, term()}
  def create_repository(path, %Forge.Projects.Project{} = project) do
    with :ok <- init_bare(path),
         # `Hooks.install/2` also points HEAD at the default branch. A bare repository `git init`
         # made points HEAD at whatever git's default is, which a worker's `clone --branch
         # <default>` then cannot find; not harmless once the clone comes over the wire.
         :ok <- Forge.Git.Hooks.install(path, project),
         # And a commit on it. Everything the platform does starts from the default branch — a
         # ticket's base, a conversation's branch, a merge's destination — and `pre-receive`
         # lets nothing but the platform's own merge write it, so no push could create it.
         do: ensure_initial_commit(path, project.default_branch)
  end

  @doc "The hooks and the configuration they read (`Forge.Git.Hooks.install/2`)."
  @spec install_hooks(String.t(), Forge.Projects.Project.t()) :: :ok | {:error, term()}
  def install_hooks(path, %Forge.Projects.Project{} = project),
    do: Forge.Git.Hooks.install(path, project)

  @doc "Removes the repository at `path`, and what is in it."
  @spec drop_repository(String.t()) :: :ok
  def drop_repository(path) do
    File.rm_rf(path)
    :ok
  end

  # **Both clauses of the check are equivalent mutants** that `Forge.Projects.Project` documents:
  # git reads the operand after `--branch` as a name even when it looks like an option, so a name
  # that is refused is refused here too.
  @doc "Whether `branch` is a name git accepts for a branch (`git check-ref-format --branch`)."
  @spec valid_branch_name?(String.t()) :: boolean()
  def valid_branch_name?(branch) do
    {_out, code} =
      spawn_cmd("git", ["check-ref-format", "--branch", branch], stderr_to_stdout: true)

    code == 0
  end

  @root_message """
  Empty

  Made by forge so the default branch exists. Everything else starts from it: a ticket's base
  commit, a conversation's branch, and the merge that puts work back.
  """

  @doc """
  Makes sure `branch` exists, with an empty root commit if the repository has nothing yet.

  A bare repository `git init` made has no commits, so its default branch is unborn — and
  everything the platform does starts from it. A conversation forks its branch from it, a ticket
  takes its base commit from it, and a merge fast-forwards onto it; all three fail on a repository
  that has never been written to, with an error naming a ref rather than the situation.

  Nothing can fix that from outside either: `pre-receive` lets only the platform's own merge write
  the default branch, so there is no push an operator could make to create it. The first commit
  has to be the platform's, and this is it.

  Written with `commit-tree` and `update-ref` rather than a worktree: there is nothing to check
  out, and the empty tree is a constant.
  """
  @spec ensure_initial_commit(repo(), String.t()) :: :ok | {:error, term()}
  def ensure_initial_commit(repo, branch) do
    if branch_exists?(repo, branch) do
      :ok
    else
      create_root_commit(repo, branch)
    end
  end

  defp create_root_commit(repo, branch) do
    {name, email} = identity()
    env = [{"GIT_AUTHOR_NAME", name}, {"GIT_AUTHOR_EMAIL", email}] ++ committer_env()

    with {:ok, tree} <- empty_tree(repo, write: true),
         {:ok, sha} <- run(repo, ["commit-tree", {:data, tree}, "-m", @root_message], env: env),
         {:ok, _out} <-
           run(repo, ["update-ref", {:data, "refs/heads/" <> branch}, {:data, String.trim(sha)}],
             env: env
           ) do
      :ok
    end
  end

  @doc """
  The empty tree, written into `repo` and named.

  `hash-object -w -t tree /dev/null` writes it and prints its id. `mktree` would want it on
  stdin, and `run/3` has no stdin to give — nor should it grow one for this. The empty tree's id
  is also a well-known constant, and is deliberately not hard-coded here: it is only constant for
  SHA-1, and a repository can be SHA-256.

  **`write: true` only when a commit will reference it.** Git carries the empty tree as a cached
  object, so `cat-file`, `commit-tree` and `diff` all accept its id in a repository holding no
  objects at all — which is why a page reading a root commit's diff against it needs nothing
  written, and why browsing a repository writes nothing whatsoever.

  A commit that *references* it is the other case, and the difference is observable:
  `commit-tree` accepts the unwritten id happily and `git clone` of the result checks out fine,
  but `git fsck` on that repository then reports `missing tree 4b825dc…` for ever. So
  `create_root_commit/2` writes it and nothing else does.
  """
  @spec empty_tree(repo(), keyword()) :: {:ok, sha()} | {:error, term()}
  def empty_tree(repo, opts \\ []) do
    write = if Keyword.get(opts, :write, false), do: ["-w"], else: []

    with {:ok, out} <- run(repo, ["hash-object"] ++ write ++ ["-t", "tree", "/dev/null"]) do
      {:ok, String.trim(out)}
    end
  end

  @doc """
  The identity the platform's own commits and tags carry: `forge <forge@localhost>`, stated rather
  than left to the host's passwd entry, which is a different identity on every host and none at all
  in a container (`Forge.Merge` and the release tag both rely on it).
  """
  @spec identity() :: {String.t(), String.t()}
  def identity, do: {"forge", "forge@localhost"}

  @doc "`identity/0` as the committer environment of a git call."
  @spec committer_env() :: [{String.t(), String.t()}]
  def committer_env do
    {name, email} = identity()
    [{"GIT_COMMITTER_NAME", name}, {"GIT_COMMITTER_EMAIL", email}]
  end

  @doc """
  Pushes `refspec` into `repo` itself with `FORGE_INTERNAL=1`, which is what `pre-receive` accepts
  as the platform's own write. **Set here and nowhere else**, and the git endpoint removes it from
  every child it spawns, so nothing on the network can claim it.

  Pushing over the local transport spawns `receive-pack`, which runs both hooks: the platform's
  writes are enforced by, and mirrored by, the code path a job's push takes
  (`docs/design/git-hosting.md` § The merge). `{:error, reason}` carries git's own report.

  `lease: {ref, sha}` adds `--force-with-lease=<ref>:<sha>`: the push is refused unless `ref` is at
  `sha`, which is how a write that decided from a head it read keeps from overwriting what was
  pushed since (`docs/design/git-hosting.md` § Where it runs, and what a conflict does). **A lease is
  a force that is conditional on `ref` being at `sha`**, so it also lets a push that is not a
  fast-forward of `sha` replace it: the caller pushes a descendant of `sha`, as `Forge.Update` does
  by construction (a merge of it, or the default branch it is already in).
  """
  @spec push_internal(repo(), String.t(), keyword()) :: :ok | {:error, term()}
  def push_internal(repo, refspec, opts \\ []) do
    lease =
      case Keyword.fetch(opts, :lease) do
        {:ok, {ref, sha}} -> ["--force-with-lease=#{ref}:#{sha}"]
        :error -> []
      end

    case run(repo, ["push", "--quiet"] ++ lease ++ [".", {:data, refspec}],
           env: [{"FORGE_INTERNAL", "1"}]
         ) do
      {:ok, _out} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The absolute path of `name` (`"git"`, `"sh"`), found once and kept in `:persistent_term`.

  **Every process the platform starts for git goes by this path.** `System.cmd/3` given a bare name
  runs `:os.find_executable/1` on each call, which splits the whole `PATH` — 8,263 characters in the
  devshell — and stats directories until one holds the file: 1.3 to 1.9 ms of the BEAM's CPU per
  spawn against 0.4 ms by path, over about 90,000 spawns a gate run (ticket 68). A name that is
  not found is not remembered, and is handed on as the bare name, so the failure is `System.cmd/3`'s
  own `:enoent` as before.
  """
  @spec executable(String.t()) :: String.t()
  def executable(name) do
    key = {__MODULE__, :executable, name}

    case :persistent_term.get(key, nil) do
      nil ->
        case System.find_executable(name) do
          nil ->
            name

          path ->
            :persistent_term.put(key, path)
            path
        end

      path ->
        path
    end
  end

  @doc """
  `System.cmd/3` for `"git"` or `"sh"`, by `executable/1`, announcing the spawn as the telemetry
  event `[:forge, :git, :spawn]` with `%{executable: path, args: args}`. **With `Forge.Git.Reader`,
  which announces its own, the places the platform starts a git process**, so that a test can count
  them (`Forge.GitSpawnTest`): the cost of a question is the number of processes it takes.
  """
  @spec spawn_cmd(String.t(), [String.t()], keyword()) :: {String.t(), non_neg_integer()}
  def spawn_cmd(name, args, opts \\ []) do
    path = executable(name)
    :telemetry.execute([:forge, :git, :spawn], %{}, %{executable: path, args: args})
    System.cmd(path, args, with_spawn_env(opts))
  end

  # What the node's own environment holds, for a child to inherit (`System.cmd/3` hands a child the
  # VM's environment plus its `:env`). **Nothing sets `:spawn_env` outside a test**: a test says
  # "the VM had this variable" for its own processes (`ForgeTest.Config`) without writing the VM's.
  # What the call itself puts in `:env` wins, as it does over the VM's own.
  defp with_spawn_env(opts) do
    case Forge.Config.get_env(:spawn_env, []) do
      [] ->
        opts

      inherited ->
        Keyword.update(opts, :env, inherited, fn env ->
          Enum.uniq_by(env ++ inherited, &elem(&1, 0))
        end)
    end
  end

  @doc "Resolves a ref to a commit sha."
  @spec resolve(repo(), String.t()) :: {:ok, sha()} | {:error, {:unknown_ref, String.t()}}
  def resolve(repo, ref) do
    case run(repo, ["rev-parse", "--verify", "--quiet", {:data, ref <> "^{commit}"}]) do
      {:ok, sha} -> {:ok, String.trim(sha)}
      # The ref travels with the error: this is called with a project's default branch and
      # with a ticket's own branch, and a caller reporting the failure cannot tell which.
      {:error, _} -> {:error, {:unknown_ref, ref}}
    end
  end

  @doc "The content of `path` at `sha`."
  @spec show(repo(), sha(), String.t()) :: {:ok, String.t()} | {:error, :not_found}
  def show(repo, sha, path) do
    case run(repo, ["show", {:data, "#{sha}:#{path}"}]) do
      {:ok, content} -> {:ok, content}
      {:error, _} -> {:error, :not_found}
    end
  end

  @doc """
  The size in bytes of the blob at `path` in `sha`, without reading it.

  What `show/3` would return the length of, asked first: a caller that draws a bounded slice of a
  file has to be able to refuse the file before it is in memory, and `show/3` captures all of it
  (`ForgeWeb.Presentation`). `:not_found` where git can read no object there — a missing path, an
  unknown sha.

  **And `:not_found` for a path that is not a blob**, because the size and the content would then
  be of different things. `cat-file -s` reports the size of whatever object the path resolves to:
  a tree for a directory, and for a gitlink — a `160000` entry, which an agent can commit on its
  own branch — the *commit* it names, whose size is a hundred-odd bytes while `show/3` prints the
  commit with its whole diff. A caller that bounded a read by the first number and then took the
  second would have no bound at all, which is the trap `CLAUDE.md` § Rules describes: the guard
  has to use the same model as the operation it guards.
  """
  @spec blob_size(repo(), sha(), String.t()) :: {:ok, non_neg_integer()} | {:error, :not_found}
  def blob_size(repo, sha, path) do
    with {:ok, "blob"} <- object_type(repo, sha, path),
         {:ok, output} <- cat_file(repo, "-s", sha, path),
         {bytes, _rest} <- Integer.parse(String.trim(output)) do
      {:ok, bytes}
    else
      _other -> {:error, :not_found}
    end
  end

  defp object_type(repo, sha, path) do
    with {:ok, output} <- cat_file(repo, "-t", sha, path) do
      {:ok, String.trim(output)}
    end
  end

  # `{:data, …}` because the revision is composed of two values a caller was handed, and
  # `stderr: :separate` because "not a valid object name" on the terminal is noise for a question
  # whose answer is already `{:error, :not_found}`.
  defp cat_file(repo, flag, sha, path) do
    run(repo, ["cat-file", flag, {:data, "#{sha}:#{path}"}], stderr: :separate)
  end

  @spec exists?(repo(), sha(), String.t()) :: boolean()
  def exists?(repo, sha, path), do: match?({:ok, _}, show(repo, sha, path))

  @doc "Creates `branch` at `sha`. Fails if the branch exists."
  @spec create_branch(repo(), String.t(), sha()) :: :ok | {:error, term()}
  def create_branch(repo, branch, sha) do
    with {:ok, _} <- run(repo, ["branch", {:data, branch}, {:data, sha}]) do
      :ok
    end
  end

  @doc """
  Moves `branch` from `old` to `new` as a compare-and-swap (`git update-ref <ref> <new> <old>`):
  git refuses when the branch is not at `old`, so a branch somebody moved is never overwritten.

  A branch already at `new` is `:ok`, so a move whose transaction rolled back afterwards can be
  made again. That is the one case where the branch is not at `old` and nothing is lost.
  """
  @spec move_branch(repo(), String.t(), sha(), sha()) :: :ok | {:error, term()}
  def move_branch(repo, branch, new, old) do
    ref = "refs/heads/" <> branch

    case resolve(repo, ref) do
      {:ok, ^new} ->
        :ok

      _other ->
        with {:ok, _out} <- run(repo, ["update-ref", {:data, ref}, {:data, new}, {:data, old}]),
             do: :ok
    end
  end

  @spec branch_exists?(repo(), String.t()) :: boolean()
  def branch_exists?(repo, branch), do: match?({:ok, _}, resolve(repo, "refs/heads/" <> branch))

  @doc """
  Deletes `branch`. A branch that is not there is not an error — this runs after work that may
  already have removed it, and failing then would report a problem that is not one.

  `-D` rather than `-d`: the branch may not be merged, which is the caller's decision and not
  git's. What keeps a merged commit reachable afterwards is the pin under `refs/forge/*`.
  """
  @spec delete_branch(repo(), String.t()) :: :ok | {:error, term()}
  def delete_branch(repo, branch) do
    if branch_exists?(repo, branch) do
      with {:ok, _out} <- run(repo, ["branch", "-D", {:data, branch}]), do: :ok
    else
      :ok
    end
  end

  @doc "Checks `branch` out into a new worktree at `dir`, which must not exist."
  @spec worktree_add(repo(), String.t(), String.t()) :: :ok | {:error, term()}
  def worktree_add(repo, dir, branch) do
    File.mkdir_p!(Path.dirname(dir))

    with {:ok, _} <- run(repo, ["worktree", "add", "--quiet", {:data, dir}, {:data, branch}]) do
      :ok
    end
  end

  @doc """
  Returns the existing worktree at `dir` to `branch`'s head, discarding everything that was
  not committed. Ignored files are left alone, so a build directory survives.
  """
  @spec worktree_reset(String.t(), String.t()) :: :ok | {:error, term()}
  def worktree_reset(dir, branch) do
    with {:ok, _} <- run(dir, ["reset", "--quiet", "--hard", {:data, "refs/heads/" <> branch}]),
         {:ok, _} <- run(dir, ["clean", "--quiet", "-fd"]) do
      :ok
    end
  end

  @doc "Removes the worktree at `dir`, discarding uncommitted changes."
  @spec worktree_remove(repo(), String.t()) :: :ok | {:error, term()}
  def worktree_remove(repo, dir) do
    with {:ok, _} <- run(repo, ["worktree", "remove", "--force", {:data, dir}]) do
      :ok
    end
  end

  # A path is printed as it is written, not with every byte outside ASCII escaped: `résumé.md`
  # and not `"r\303\251sum\303\251.md"`. Only a path with a quote, a backslash or a control
  # character in it is still quoted, the same way in the patch and in `--numstat`, and
  # `unquote/1` reads it back.
  @paths_as_written ["-c", "core.quotePath=false"]

  def config_get(repo, key) do
    case run(repo, ["config", "--local", "--get", key]) do
      {:ok, value} -> {:ok, String.trim(value)}
      {:error, _reason} -> :error
    end
  end

  def config_put(repo, key, nil) do
    case run(repo, ["config", "--local", "--unset", key]) do
      {:ok, _out} -> :ok
      # `--unset` answers 5 for a key that was not set, which is not a failure.
      {:error, {5, _out}} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  def config_put(repo, key, value) do
    with {:ok, _out} <- run(repo, ["config", "--local", key, value]), do: :ok
  end

  def config_list(repo, regexp) do
    case run(repo, ["config", "--local", "--get-regexp", regexp]) do
      {:ok, out} ->
        for line <- String.split(out, "\n", trim: true),
            [key, value] <- [String.split(line, " ", parts: 2) |> pad()],
            do: {key, String.trim(value)}

      # Exit 1 is "nothing matches".
      {:error, _reason} ->
        []
    end
  end

  defp pad([key]), do: [key, ""]
  defp pad(pair), do: pair

  def config_remove_section(repo, section) do
    case run(repo, ["config", "--local", "--remove-section", section]) do
      {:ok, _out} -> :ok
      # 128 is "no such section", which is the state the caller wanted anyway.
      {:error, {128, _out}} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # **The message goes in a file, not in `argv`.** `-m` makes it one argument, and Linux caps a
  # single argument at `MAX_ARG_STRLEN`, 128 KiB — an eighth of the 1 MiB `ForgeCore.Document`
  # allows — so a long message failed with "Argument list too long", which reached the operator
  # as the stuck reason `could not merge: {7, ""}`. Guarding it would have meant a second bound
  # beside the document's, disagreeing with it (`CLAUDE.md` § Rules); `-F` has no bound to
  # disagree with. It also ends the `-m` hazard the old comment here described: nothing about the
  # message reaches `argv` at all, so a message beginning with a dash is no longer a special case.
  #
  # The file is `Forge.Git.with_scratch_file/3`'s and not this module's own: the first version
  # here named it with `System.unique_integer/1` alone, which is unique within one BEAM, so a
  # second platform node or a second `bin/check` in a sibling worktree could remove this file —
  # or write its own message into it — between the write and the commit. That helper is where
  # both git scratch files are made, and where the pid and the exclusive create live.
  #
  # **`parents` is a list** because an update step's merge has two (`Forge.Update`): the ticket's
  # head, then the default branch's. The merge into the default branch passes one.
  @doc """
  Writes a commit of `tree` with `parents` and `message` and returns its sha. `author` is
  `{name, email}`, or nil when the platform is the author as well as the committer.

  **Both are stated, always**: `commit-tree` with no committer falls back to the host's passwd entry
  and its hostname, which is a different commit on every host and no commit at all somewhere that
  has neither (a container image, a worker machine with a private HOME), and a missing author fell
  back the same way (`docs/design/git-hosting.md` § The per-job token).
  """
  def commit_tree(repo, tree, parents, message, author) do
    {name, email} = author || identity()
    env = [{"GIT_AUTHOR_NAME", name}, {"GIT_AUTHOR_EMAIL", email}] ++ committer_env()
    parent_args = Enum.flat_map(parents, &["-p", {:data, &1}])

    with_scratch_file("merge-message", message, fn file ->
      with {:ok, sha} <-
             run(repo, ["commit-tree", {:data, tree}] ++ parent_args ++ ["-F", {:data, file}],
               env: env,
               stderr: :separate
             ) do
        {:ok, String.trim(sha)}
      end
    end)
  end

  # `merge-tree --write-tree` prints the merged tree, then — on a conflict, exit 1 — a block of
  # `<mode> <oid> <stage>\t<path>` lines, then its messages.
  @doc """
  Merges `approved` into `head` in memory and writes no ref: `{:ok, tree}`, or `{:conflict, paths}`,
  the paths as `conflicted_paths/1` reads them.
  """
  def merge_tree(repo, head, approved) do
    case run(
           repo,
           ["merge-tree", "--write-tree", "--messages", {:data, head}, {:data, approved}],
           stderr: :separate
         ) do
      {:ok, out} ->
        {:ok, out |> String.split("\n", parts: 2) |> hd() |> String.trim()}

      {:error, {1, out}} ->
        # A real conflict names its paths; exit 1 with none is git refusing (a commit that is not there).
        case conflicted_paths(out) do
          [] -> {:error, {1, out}}
          paths -> {:conflict, paths}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The third producer of paths in this product, after `Forge.Git`'s `--numstat` and `ls-tree`:
  # these go into an event payload and into a ticket's stuck reason, so JSON and Postgres carry
  # them. Unlike those two, **this one is about reading and not about safety**: `merge_tree/3`
  # does not pass `core.quotePath=false`, so git has already quoted anything it cannot print and
  # what arrives is ASCII either way. What the pair does is put the name back in the form the
  # rest of the product uses — `résumé.md` rather than `"r\303\251sum\303\251.md"`, and the
  # escaped form kept only where there is no readable one.
  #
  # Unquoting first is what makes it a normalisation rather than a second encoding: without it
  # a name git had already quoted came out as `"\"caf\\351.md\""`, which is safe and is not
  # the file's.
  defp conflicted_paths(out) do
    out
    |> String.split("\n")
    |> Enum.flat_map(fn line ->
      case String.split(line, "\t", parts: 2) do
        [_info, path] -> [path |> unquote_path() |> printable_path()]
        _other -> []
      end
    end)
    |> Enum.uniq()
  end

  @doc """
  The diff from `base` to `head`, as a patch. `paths` narrows it to those files, **each as a literal
  pathspec** (`--literal-pathspecs`): a path with a `*` or a `?` in it is that file and no glob, and
  one starting with `:` is a path and no magic.

  Options: `renames: false` reads a rename as a removal and an addition (`--no-renames`), the way
  `diff_stat/4` was asked, so a patch of one path and the list it came from agree. `max_bytes:`
  reads the patch through `stream/4` and stops the moment it passes that many bytes, answering
  `{:error, {:too_large, max_bytes}}` — a patch is not read whole to be refused.
  """
  @spec diff(repo(), sha(), String.t(), [String.t()], keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def diff(repo, base, head, paths \\ [], opts \\ []) do
    args = diff_args("diff", [], base, head, paths, opts)

    case Keyword.fetch(opts, :max_bytes) do
      {:ok, max} -> bounded_diff(repo, args, max)
      :error -> run(repo, args, stderr: :separate)
    end
  end

  # `renames: false` reads a rename as a removal and an addition.
  defp renames_flag(opts) do
    if Keyword.get(opts, :renames, true), do: [], else: ["--no-renames"]
  end

  defp diff_args(command, flags, base, head, paths, opts) do
    renames = renames_flag(opts)
    paths = Enum.map(paths, &{:path, &1})

    @paths_as_written ++
      ["--literal-pathspecs", command] ++
      flags ++
      renames ++
      [{:data, "#{base}..#{head}"}] ++
      if(paths == [], do: [], else: ["--"] ++ paths)
  end

  defp bounded_diff(repo, args, max) do
    reducer = fn chunk, {size, acc} ->
      size = size + byte_size(chunk)
      if size > max, do: {:halt, {size, acc}}, else: {:cont, {size, [acc | chunk]}}
    end

    case stream(repo, args, {0, []}, reducer) do
      {:ok, {size, _acc}} when size > max -> {:error, {:too_large, max}}
      {:ok, {_size, acc}} -> {:ok, IO.iodata_to_binary(acc)}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The hunks of the change to one `path`, as `{old_start, old_count, new_start, new_count}`, read
  from `git diff -U0` and keeping only the `@@` lines as they stream by: a file whose patch is
  hundreds of megabytes is answered without holding it. A count git leaves out is 1. Renames are
  off, so a path that was renamed is a deletion at one name and an addition at the other. `[]` for
  a file with no text change (binary, a mode, a path not in the change).
  """
  @spec hunks(repo(), sha(), String.t(), String.t()) ::
          {:ok, [{non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer()}]}
          | {:error, term()}
  def hunks(repo, base, head, path) do
    args = diff_args("diff", ["-U0", "--no-ext-diff"], base, head, [path], renames: false)

    reducer = fn chunk, state -> {:cont, Forge.Git.Hunks.feed(state, chunk)} end

    with {:ok, state} <- stream(repo, args, Forge.Git.Hunks.new(), reducer) do
      {:ok, Forge.Git.Hunks.finish(state)}
    end
  end

  @max_binary_probe 8000

  @doc """
  Lines `from..from + count - 1` (1-based) of the blob at `path` in `sha`, read as a stream that is
  stopped after the first line past the window: `{:ok, %{lines, more, binary}}`, `more` being
  whether a line follows the window. A line has its trailing `\\r` taken off, and a final newline
  ends the last line without starting another. **A line is cut at `Forge.Git.max_line_bytes/0`**
  and says so (`Forge.Git.cut_line/1`): only that much of it is kept, so a one-line file of
  300 MB is never held, copied or sent whole by the process that asked. **Memory is bounded, time
  is not**: git still writes the whole line and the rest of it passes through the port, in chunks
  that are split and dropped, before the next line is found.
  `binary` is git's rule, a NUL in the first 8,000 bytes, and then there are no lines. `{:error, :not_found}` for anything that is not a blob there
  (`blob_size/3`'s rule: a tree and a gitlink are no file).
  """
  @spec blob_lines(repo(), sha(), String.t(), pos_integer(), pos_integer()) ::
          {:ok, %{lines: [String.t()], more: boolean(), binary: boolean()}}
          | {:error, :not_found}
  def blob_lines(repo, sha, path, from, count)
      when is_integer(from) and from >= 1 and is_integer(count) and count >= 1 do
    with {:ok, "blob"} <- object_type(repo, sha, path),
         {:ok, state} <-
           stream(
             repo,
             ["cat-file", "blob", {:data, "#{sha}:#{path}"}],
             %{
               seen: 0,
               partial: [],
               begun: false,
               done: 0,
               size: 0,
               lines: [],
               more: false,
               binary: false
             },
             &read_lines(&1, &2, from, count)
           ) do
      {:ok, finish_lines(state, from, count)}
    else
      _other -> {:error, :not_found}
    end
  end

  defp read_lines(chunk, state, from, count) do
    probe = max(min(byte_size(chunk), @max_binary_probe - state.seen), 0)
    state = %{state | seen: state.seen + byte_size(chunk)}

    if :binary.match(binary_part(chunk, 0, probe), <<0>>) != :nomatch do
      {:halt, %{state | binary: true, lines: []}}
    else
      take_lines(state, :binary.split(chunk, "\n", [:global]), {from, from + count - 1})
    end
  end

  # `partial` is the line begun and not finished, as iodata kept only while the line is inside the
  # window (so a long line outside it costs nothing); `begun` is whether any of it was seen.
  defp take_lines(state, [piece], window) do
    state = add_piece(state, piece, window)
    {if(state.more, do: :halt, else: :cont), state}
  end

  defp take_lines(state, [piece | rest], window) do
    state = state |> add_piece(piece, window) |> complete_line(window)
    if state.more, do: {:halt, state}, else: take_lines(state, rest, window)
  end

  defp add_piece(state, "", _window), do: state

  defp add_piece(state, piece, {from, last}) do
    number = state.done + 1
    state = %{state | begun: true}

    cond do
      # A line past the window, begun, is what `more` says.
      number > last -> %{state | more: true}
      number >= from -> keep_piece(state, piece)
      true -> state
    end
  end

  # Two bytes more than `Forge.Git.max_line_bytes/0` of a line are kept: all `cut_line/1` needs to
  # know the line is longer, after `trim_cr/1` has taken a `\r` off (which is one of them). A line
  # of 300 MB in the window is never held: its chunks are read, split and dropped.
  #
  # Equivalent mutant, for what `blob_lines/5` answers: `max + 2` without `- state.size` keeps up to
  # that much of *each* piece of a line, and `cut_line/1` then takes the first `max` bytes, which are
  # the line's own (the first piece cut is cut past them). What it changes is the memory held for a
  # line of many chunks, which no answer shows; so no test of the answer can fail it.
  defp keep_piece(state, piece) do
    room = Forge.Git.max_line_bytes() + 2 - state.size
    kept = binary_part(piece, 0, max(min(room, byte_size(piece)), 0))
    %{state | partial: [kept | state.partial], size: state.size + byte_size(kept)}
  end

  defp complete_line(state, {from, last}) do
    number = state.done + 1
    text = if number in from..last//1, do: line_text(state.partial)
    state = %{state | done: number, partial: [], begun: false, size: 0}

    cond do
      number > last -> %{state | more: true}
      text -> %{state | lines: [text | state.lines]}
      true -> state
    end
  end

  defp line_text(partial),
    do: partial |> Enum.reverse() |> IO.iodata_to_binary() |> trim_cr() |> Forge.Git.cut_line()

  defp finish_lines(%{binary: true}, _from, _count), do: %{lines: [], more: false, binary: true}

  defp finish_lines(state, from, count) do
    # The stream ended on a line with no newline: it is the last line, when it is in the window.
    lines =
      if state.begun and not state.more and (state.done + 1) in from..(from + count - 1)//1,
        do: [line_text(state.partial) | state.lines],
        else: state.lines

    %{lines: Enum.reverse(lines), more: state.more, binary: false}
  end

  defp trim_cr(line), do: String.replace_suffix(line, "\r", "")

  @doc """
  Runs git with `args` in `dir` as a stream: each chunk of its stdout goes to `fun`, with `acc`,
  which answers `{:cont, acc}` or `{:halt, acc}`. On a halt the port is closed — git is sent
  SIGPIPE at its next write — and `{:ok, acc}` returned. `{:error, {status, stderr}}` when git
  exits non-zero before that. The same `{:data, …}` guard, environment, executable and
  `[:forge, :git, :spawn]` announcement as `run/3`.

  Closing the port is what ends git early: without it git runs to its end into a port nobody
  reads, and the process that asked is sent what git wrote after the halt (a LiveView would be
  handed megabytes of messages it does not expect). Tested: `Forge.Git.CliStreamTest`.
  """
  @spec stream(String.t(), [arg()], acc, (binary(), acc -> {:cont, acc} | {:halt, acc})) ::
          {:ok, acc} | {:error, {integer(), String.t()} | {:not_a_rev, String.t()}}
        when acc: term()
  def stream(dir, args, acc, fun) do
    env =
      [{"GIT_TERMINAL_PROMPT", "0"}] ++ Forge.Config.get_env(:git_env, []) ++ spawn_env()

    with {:ok, argv} <- argv(args) do
      case with_scratch_file("git", "", &streamed(dir, argv, env, &1, acc, fun)) do
        {:error, {:scratch_file, _reason}} -> {:error, {1, "no scratch file for stderr"}}
        result -> result
      end
    end
  end

  defp spawn_env, do: Forge.Config.get_env(:spawn_env, [])

  defp streamed(dir, argv, env, err, acc, fun) do
    path = executable("sh")
    args = ["-c", ~s(exec git "$@" 2>"$0"), err | argv]
    :telemetry.execute([:forge, :git, :spawn], %{}, %{executable: path, args: args})

    port =
      Port.open({:spawn_executable, path}, [
        :binary,
        :exit_status,
        :use_stdio,
        :hide,
        args: args,
        cd: dir,
        env: for({key, value} <- env, do: {String.to_charlist(key), String.to_charlist(value)})
      ])

    case collect(port, acc, fun) do
      {:halted, acc} -> {:ok, acc}
      {:done, acc} -> {:ok, acc}
      {:failed, status} -> {:error, {status, File.read!(err)}}
    end
  end

  defp collect(port, acc, fun) do
    receive do
      {^port, {:data, data}} ->
        case fun.(data, acc) do
          {:cont, acc} -> collect(port, acc, fun)
          {:halt, acc} -> halt(port, acc)
        end

      {^port, {:exit_status, 0}} ->
        {:done, acc}

      {^port, {:exit_status, status}} ->
        {:failed, status}
    end
  end

  defp halt(port, acc) do
    # git may have exited between the last data and this close, and a port that has exited is closed
    # already: closing it again raises `ArgumentError`, and that is not a failure of the read.
    try do
      Port.close(port)
    rescue
      ArgumentError -> :ok
    end

    flush(port)
    {:halted, acc}
  end

  defp flush(port) do
    receive do
      {^port, _message} -> flush(port)
    after
      0 -> :ok
    end
  end

  @doc """
  A path as git prints it, unquoted: git wraps one containing a quote, a backslash or a control
  character in double quotes with C escapes (`\"`, `\\`, `\t`, octal bytes), and prints any
  other as it is.
  """
  @spec unquote_path(String.t()) :: String.t()
  def unquote_path("\"" <> quoted) do
    # One closing quote, not every trailing one: `String.trim_trailing/2` took them all, so a
    # path that is itself quoted — `"quoted"`, which git prints as `"\"quoted\""` — came back
    # with its last escape eaten and did not round-trip through `printable_path/1`.
    quoted |> String.replace_suffix("\"", "") |> unescape(<<>>)
  end

  def unquote_path(path), do: path

  defp unescape(<<>>, acc), do: acc

  defp unescape(<<"\\", a, b, c, rest::binary>>, acc)
       when a in ?0..?3 and b in ?0..?7 and c in ?0..?7,
       do: unescape(rest, <<acc::binary, (a - ?0) * 64 + (b - ?0) * 8 + (c - ?0)>>)

  defp unescape(<<"\\", char, rest::binary>>, acc),
    do: unescape(rest, <<acc::binary, escaped(char)>>)

  defp unescape(<<char, rest::binary>>, acc), do: unescape(rest, <<acc::binary, char>>)

  @doc """
  A path as a page may draw it and as JSON may carry it: as git printed it when that is text, and
  C-escaped in double quotes — git's own form for a path it cannot print — when it is not.

  **Every path this module returns has been through it.** A repository may hold a file whose name
  is not valid UTF-8 (`caf\xE9.txt`), and `@paths_as_written` plus `ls-tree -z` are exactly what
  make git hand those bytes over raw rather than quoted. Drawn into a page they make the rendered
  HTML invalid UTF-8, and `Phoenix.Socket.V2.JSONSerializer.encode!/1` then raises on it in the
  socket's own transport process — taking every LiveView on that connection down, not just the
  page that drew the name. The same byte in a JSON response is a 500 from `Jason`.

  It is applied here rather than at each place a path is drawn so that the rule cannot be
  forgotten by the next caller: nothing downstream has to remember anything, because there is
  nothing left to remember it about.

  `unquote_path/1` is its exact inverse, which is what lets a path make the round trip out to a
  browser and back into a git argument. A path that is already quoted-looking — one that begins
  with a `"` — is escaped too, so that the inverse has only one reading.
  """
  @spec printable_path(String.t()) :: String.t()
  def printable_path(path) do
    if String.valid?(path) and not String.starts_with?(path, "\"") and not control?(path),
      do: path,
      else: escape(path)
  end

  defp control?(path), do: String.to_charlist(path) |> Enum.any?(&(&1 < 0x20))

  # The form `unquote_path/1` reads: double quotes around it, `\\` and `\"` escaped, the escapes
  # git itself prints for a tab or a newline, and every other byte outside printable ASCII as
  # three octal digits.
  defp escape(path), do: "\"" <> escape(path, <<>>) <> "\""

  defp escape(<<>>, acc), do: acc

  defp escape(<<byte, rest::binary>>, acc) when byte in [?\\, ?"],
    do: escape(rest, <<acc::binary, ?\\, byte>>)

  defp escape(<<byte, rest::binary>>, acc) when byte in 0x20..0x7E,
    do: escape(rest, <<acc::binary, byte>>)

  defp escape(<<byte, rest::binary>>, acc) do
    case escape_char(byte) do
      nil -> escape(rest, <<acc::binary, octal(byte)::binary>>)
      char -> escape(rest, <<acc::binary, ?\\, char>>)
    end
  end

  defp escape_char(?\t), do: ?t
  defp escape_char(?\n), do: ?n
  defp escape_char(?\r), do: ?r
  defp escape_char(7), do: ?a
  defp escape_char(?\b), do: ?b
  defp escape_char(?\f), do: ?f
  defp escape_char(?\v), do: ?v
  defp escape_char(_byte), do: nil

  defp octal(byte),
    do: "\\" <> (byte |> Integer.to_string(8) |> String.pad_leading(3, "0"))

  defp escaped(?t), do: ?\t
  defp escaped(?n), do: ?\n
  defp escaped(?r), do: ?\r
  defp escaped(?a), do: 7
  defp escaped(?b), do: ?\b
  defp escaped(?f), do: ?\f
  defp escaped(?v), do: ?\v
  defp escaped(char), do: char

  @doc """
  Per-file line counts from `base` to `head`: `{path, added, removed}`, binary files as `:binary`.
  `renames: false` reads a rename as a removal and an addition (`--no-renames`).
  """
  @spec diff_stat(repo(), sha(), String.t(), keyword()) ::
          {:ok, [{String.t(), non_neg_integer() | :binary, non_neg_integer() | :binary}]}
          | {:error, term()}
  def diff_stat(repo, base, head, opts \\ []) do
    with {:ok, out} <-
           run(repo, diff_args("diff", ["--numstat"], base, head, [], opts), stderr: :separate) do
      {:ok, out |> String.split("\n", trim: true) |> Enum.map(&numstat_line/1)}
    end
  end

  defp numstat_line(line) do
    case String.split(line, "\t", parts: 3) do
      [added, removed, path] ->
        {path |> unquote_path() |> printable_path(), count(added), count(removed)}

      _other ->
        {line, :binary, :binary}
    end
  end

  defp count("-"), do: :binary
  defp count(value), do: String.to_integer(value)

  @doc """
  What is directly in `dir` at `sha`: each entry's name, its path from the repository's root and
  its kind — `:blob`, `:link` (a symbolic link, which git stores as a blob of its own mode),
  `:tree`, or `:commit` for a submodule — and `lfs`, the size of the object a Git LFS pointer
  stands for, or nil for any entry that is not one. None when `dir` is not there.

  NUL-separated, so a name git would quote arrives as it was written.
  """
  @spec ls_dir(repo(), sha(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def ls_dir(repo, sha, dir) do
    # The repository's root is no pathspec at all: `ls-tree -z <sha> -- "/"` is a path that
    # matches nothing, not "everything at the top", so a root asked for with one came back empty.
    pathspec = if dir == "", do: [], else: ["--", {:path, dir <> "/"}]

    with {:ok, out} <-
           run(repo, ["ls-tree", "-z", "-l", {:data, sha}] ++ pathspec, stderr: :separate) do
      entries = out |> String.split(<<0>>, trim: true) |> Enum.map(&tree_entry/1)
      {:ok, mark_lfs(repo, entries)}
    end
  end

  @doc """
  What is at each of `paths` in `sha`, in one `ls-tree`: a file as itself, a path ending in `/` as
  what is directly inside it. The entries `ls_dir/3` gives, without its look at whether a small blob
  is an LFS pointer — which costs a further process (a `cat-file`) when a small blob is listed and which a caller that wants names and
  kinds does not need. And no `stderr: :separate`, which is a `sh`, a scratch file and the read of
  it for a command that writes nothing to stderr when it works.
  """
  @spec ls_paths(repo(), sha(), [String.t()]) :: {:ok, [map()]} | {:error, term()}
  def ls_paths(repo, sha, paths) do
    with {:ok, out} <-
           run(
             repo,
             ["ls-tree", "-z", "-l", {:data, sha}, "--"] ++ Enum.map(paths, &{:path, &1})
           ) do
      {:ok, out |> String.split(<<0>>, trim: true) |> Enum.map(&tree_entry/1)}
    end
  end

  # `-l` pads the size, so the meta is split on whitespace; a tree and a submodule have `-`.
  defp tree_entry(line) do
    [meta, path] = String.split(line, "\t", parts: 2)
    [mode, type, object, size] = String.split(meta)

    %{
      name: path |> Path.basename() |> printable_path(),
      path: printable_path(path),
      kind: tree_kind(mode, type),
      object: object,
      bytes: parse_size(size)
    }
  end

  defp tree_kind("120000", _type), do: :link
  defp tree_kind(_mode, "tree"), do: :tree
  defp tree_kind(_mode, "commit"), do: :commit
  defp tree_kind(_mode, _blob), do: :blob

  defp parse_size(size) do
    case Integer.parse(size) do
      {bytes, ""} -> bytes
      _none -> nil
    end
  end

  # A blob that could be a Git LFS pointer — a regular file of 100 to 1023 bytes, a window that is
  # **a cost guard and an equivalent mutant at both ends**: `Pointer.parse/1` decides, and refuses
  # anything of 1024 bytes or more, or too short to hold a version, an oid and a size — is read, all of
  # them in one `cat-file --batch`, and an entry whose content is a valid pointer says so: `lfs` is
  # the size of the object it stands for, else nil. The rule that decides is
  # `Forge.Git.Lfs.Pointer`'s, and what a tree draws is the same as what its file screen draws.
  defp mark_lfs(repo, entries) do
    candidates =
      for %{kind: :blob, bytes: bytes, object: object} <- entries,
          is_integer(bytes) and bytes >= 100 and bytes < 1024,
          uniq: true,
          do: object

    sizes = pointer_sizes(repo, candidates)

    Enum.map(entries, fn entry ->
      entry |> Map.put(:lfs, Map.get(sizes, entry.object)) |> Map.delete(:object)
    end)
  end

  # `%{blob sha => size of the object it points at}` for the blobs among `shas` that are pointers.
  defp pointer_sizes(_repo, []), do: %{}

  defp pointer_sizes(repo, shas) do
    case cat_blobs(repo, shas) do
      {:ok, blobs} ->
        for {sha, content} <- blobs,
            {:ok, %{size: size}} <- [Forge.Git.Lfs.Pointer.parse(content)],
            into: %{},
            do: {sha, size}

      {:error, _reason} ->
        %{}
    end
  end

  # `git cat-file --batch` over `shas`, which `run/3` has no way to feed: the names go in a scratch
  # file the command reads as its standard input. `{:ok, [{sha, content}]}` for the ones that exist.
  defp cat_blobs(repo, shas) do
    with_scratch_file("cat-file", Enum.map_join(shas, "", &(&1 <> "\n")), fn input ->
      case spawn_cmd("sh", ["-c", ~s(exec git cat-file --batch < "$0"), input],
             cd: repo,
             env: [{"GIT_TERMINAL_PROMPT", "0"}]
           ) do
        {out, 0} -> {:ok, batch_entries(out, [])}
        {_out, code} -> {:error, {code, "cat-file"}}
      end
    end)
  end

  # The ones among `shas` that are blobs under 1024 bytes, by `cat-file --batch-check`, which says
  # sizes and reads none of them.
  #
  # **Taking it out of `lfs_changes/3` is an equivalent mutant**: every blob it would then read whole
  # is refused by `Pointer.parse/1` all the same, so the result is the same and only the memory is
  # not. `small_blobs/2` is what is tested.
  @doc false
  @spec small_blobs(repo(), [sha()]) :: [sha()]
  def small_blobs(_repo, []), do: []

  def small_blobs(repo, shas) do
    result =
      with_scratch_file("cat-file", Enum.map_join(shas, "", &(&1 <> "\n")), fn input ->
        spawn_cmd("sh", ["-c", ~s(exec git cat-file --batch-check < "$0"), input],
          cd: repo,
          env: [{"GIT_TERMINAL_PROMPT", "0"}]
        )
      end)

    case result do
      {out, 0} -> out |> String.split("\n", trim: true) |> Enum.flat_map(&small_line/1)
      _failed -> []
    end
  end

  # `<sha> blob <size>` for a blob under 1024 bytes; nothing for a tree, a missing object or a big one.
  defp small_line(line) do
    case String.split(line, " ") do
      [sha, "blob", size] -> if String.to_integer(size) < 1024, do: [sha], else: []
      _other -> []
    end
  end

  defp batch_entries("", acc), do: Enum.reverse(acc)

  defp batch_entries(out, acc) do
    [header, rest] = String.split(out, "\n", parts: 2)

    case String.split(header, " ") do
      [sha, "blob", size] ->
        size = String.to_integer(size)
        <<content::binary-size(size), "\n", rest::binary>> = rest
        batch_entries(rest, [{sha, content} | acc])

      [_sha, _type, size] ->
        size = String.to_integer(size)
        <<_content::binary-size(size), "\n", rest::binary>> = rest
        batch_entries(rest, acc)

      [_sha, "missing"] ->
        batch_entries(rest, acc)
    end
  end

  @zero String.duplicate("0", 40)

  @doc """
  The Git LFS files that changed from `base` to `head`: `%{path => {old, new}}`, each the size of
  the object a pointer on that side stands for, or nil where the file is not a pointer there (it is
  absent, or an ordinary file). Only paths where at least one side is a pointer are listed.

  Read with `diff --raw -z --no-renames`, so a path is exactly git's and a rename is a removal and
  an addition, then the blobs on both sides that are under 1024 bytes (`small_blobs/2`) in one
  `cat-file --batch`. The paths are
  in `printable_path/1`'s form, which is `diff_stat/3`'s, so a row finds its own entry.
  """
  @spec lfs_changes(repo(), sha(), String.t()) ::
          {:ok, %{String.t() => {integer() | nil, integer() | nil}}} | {:error, term()}
  def lfs_changes(repo, base, head) do
    args = ["diff", "--raw", "-z", "--no-renames", "--abbrev=40", {:data, "#{base}..#{head}"}]

    with {:ok, out} <- run(repo, args, stderr: :separate) do
      changes = raw_changes(String.split(out, <<0>>, trim: true), [])

      shas =
        for {_path, old, new} <- changes, sha <- [old, new], sha != @zero, uniq: true, do: sha

      # Only the blobs small enough to be a pointer are read: a change may carry a 200 MB file, and
      # reading it whole to find out it is not a pointer would cost this page that much memory on
      # every render, in a project that has no LFS at all.
      sizes = pointer_sizes(repo, small_blobs(repo, shas))

      found =
        for {path, old, new} <- changes,
            sides = {Map.get(sizes, old), Map.get(sizes, new)},
            sides != {nil, nil},
            into: %{},
            do: {printable_path(path), sides}

      {:ok, found}
    end
  end

  # `:<old mode> <new mode> <old sha> <new sha> <status>` NUL `<path>` NUL, with no rename or copy
  # to carry a second path.
  defp raw_changes([], acc), do: Enum.reverse(acc)

  defp raw_changes([":" <> meta, path | rest], acc) do
    [_old_mode, _new_mode, old, new | _status] = String.split(meta, " ")
    raw_changes(rest, [{path, old, new} | acc])
  end

  defp raw_changes([_other | rest], acc), do: raw_changes(rest, acc)

  @doc """
  The repository's branches, by their short names, sorted.

  `refs/heads/` only: this is what a person is offered to look at, and the platform's own
  bookkeeping refs — `refs/forge/approved/*` and anything else outside `refs/heads/` — are not
  branches anybody chooses.
  """
  @spec branches(repo()) :: {:ok, [String.t()]} | {:error, term()}
  def branches(repo) do
    args = ["for-each-ref", "--format=%(refname:short)", "refs/heads/"]

    with {:ok, out} <- run(repo, args, stderr: :separate) do
      {:ok, out |> String.split("\n", trim: true) |> Enum.sort()}
    end
  end

  @doc """
  The paths under `pathspec` that differ from `base` to `head`, unquoted. `renames: false` reads a
  rename as a removal and an addition (`--no-renames`).
  """
  @spec changed_paths(repo(), sha(), sha(), [String.t()], keyword()) ::
          {:ok, [String.t()]} | {:error, term()}
  def changed_paths(repo, base, head, pathspec, opts \\ []) do
    pathspec = Enum.map(pathspec, &{:path, &1})
    renames = renames_flag(opts)

    args =
      @paths_as_written ++
        ["diff", "--name-only"] ++
        renames ++ [{:data, "#{base}..#{head}"}, "--" | pathspec]

    with {:ok, out} <- run(repo, args, stderr: :separate) do
      {:ok,
       out
       |> String.split("\n", trim: true)
       |> Enum.map(&(&1 |> unquote_path() |> printable_path()))}
    end
  end

  @doc """
  Whether some ref of the repository contains the commit `sha` (`git for-each-ref --contains`):
  that the repository *holds* it as part of a branch, a tag or one of forge's own refs, and not
  merely that an object of that name sits unreferenced in it. False for an object that is not a
  commit or is not there. The asking is the caller's to make after it has checked the shape of
  `sha`; a leading dash is refused here regardless (`{:data, _}`).
  """
  @spec reachable?(repo(), String.t()) :: boolean()
  def reachable?(repo, sha) do
    case run(
           repo,
           ["for-each-ref", "--count=1", "--format=%(refname)", "--contains", {:data, sha}],
           stderr: :separate
         ) do
      {:ok, out} -> String.trim(out) != ""
      {:error, _reason} -> false
    end
  end

  @doc "Whether `ancestor` is reachable from `descendant`."
  @spec ancestor?(repo(), String.t(), String.t()) :: boolean()
  def ancestor?(repo, ancestor, descendant),
    do:
      match?(
        {:ok, _},
        run(repo, ["merge-base", "--is-ancestor", {:data, ancestor}, {:data, descendant}])
      )

  @doc """
  Points `ref` at `sha`, creating it. Used for `refs/forge/approved/<n>`, which keeps an approved
  commit reachable after the ticket branch is rewritten.
  """
  @spec pin(repo(), String.t(), sha()) :: :ok | {:error, term()}
  def pin(repo, ref, sha) do
    with {:ok, _out} <- run(repo, ["update-ref", {:data, ref}, {:data, sha}]), do: :ok
  end

  @doc "Commit shas on `head` since `base`, newest first."
  @spec commits_since(repo(), sha(), String.t()) :: {:ok, [sha()]} | {:error, term()}
  def commits_since(repo, base, head) do
    with {:ok, out} <- run(repo, ["rev-list", {:data, "#{base}..#{head}"}]) do
      {:ok, String.split(out, "\n", trim: true)}
    end
  end

  @doc "The best common ancestor of `a` and `b`."
  @spec merge_base(repo(), String.t(), String.t()) :: {:ok, sha()} | {:error, term()}
  def merge_base(repo, a, b) do
    with {:ok, out} <- run(repo, ["merge-base", {:data, a}, {:data, b}]),
         do: {:ok, String.trim(out)}
  end

  # Sha, committer time, author name and subject, unit-separated: a subject may hold anything
  # but a newline, so the separator cannot be one of the characters it may hold. The subject is
  # last and the split stops before it, so a subject holding the separator is still one subject;
  # and a line with a field fewer than this asks for is not a commit, rather than a commit whose
  # author is its subject (`log_line/1`).
  @log_format "--format=%H%x1f%ct%x1f%an%x1f%s"

  @doc """
  The commits on `head` since `base`, newest first: sha, subject, author, and when each was
  committed.
  The same range as `commits_since/3`, with what a list of commits shows a person.
  """
  @spec log(repo(), String.t(), String.t(), keyword()) ::
          {:ok, [commit()]} | {:error, term()}
  def log(repo, base, head, opts \\ []) do
    # `first_parent: true` is the line a branch's own merges make, and not what each brought in.
    first = if Keyword.get(opts, :first_parent, false), do: ["--first-parent"], else: []

    with {:ok, out} <-
           run(repo, ["log", @log_format] ++ first ++ [{:data, "#{base}..#{head}"}],
             stderr: :separate
           ) do
      {:ok, commits(out)}
    end
  end

  @typedoc """
  A commit as a list of them shows it. Subject and author are made text at the source
  (`ForgeCore.Document.printable/1`), as a path is made printable: bytes that are not UTF-8 show as
  U+FFFD.
  """
  @type commit :: %{sha: sha(), subject: String.t(), author: String.t(), at: DateTime.t()}

  @doc """
  One page of `ref`'s own history, newest first: `limit` commits from `skip`, and whether there
  are more behind them — or, with `path`, only the commits that changed that path.

  A single ref rather than a range — this is the whole branch, not what one branch added — and
  one row more than `limit` is asked of git so that `more` is known without a second counting
  pass over every commit in the repository. The extra row is trimmed before it is returned.

  `path` is git's own: a path in the ref's tree, after `--`, so it is never read as a revision.
  It is marked `{:path, …}`, which may begin with a dash: after `--` git reads no options.
  """
  @spec history(repo(), String.t(), non_neg_integer(), pos_integer(), String.t() | nil) ::
          {:ok, %{commits: [commit()], more: boolean()}} | {:error, term()}
  def history(repo, ref, skip, limit, path \\ nil)
      when is_integer(skip) and skip >= 0 and is_integer(limit) and limit > 0 do
    # `skip` and `limit` are the caller's too, and they are interpolated into flags rather than
    # marked `{:data, …}` — a flag's own value is not a position git reads an option in. The
    # guard is what makes that safe rather than lucky: a binary here would put whatever it held
    # inside `--skip=`, and the mark cannot be used on something that is not a whole argument.
    only = if path, do: ["--", {:path, path}], else: []

    args =
      ["log", @log_format, "--skip=#{skip}", "--max-count=#{limit + 1}", {:data, ref}] ++ only

    with {:ok, out} <- run(repo, args, stderr: :separate) do
      commits = commits(out)
      {:ok, %{commits: Enum.take(commits, limit), more: length(commits) > limit}}
    end
  end

  @doc """
  The first parent of `sha`, or `{:error, :no_parent}` for a root commit.

  First parent only, which is what a merge commit's own diff is read against — the same reading
  `log/4`'s `first_parent: true` takes of a branch.
  """
  @spec parent(repo(), sha()) :: {:ok, sha()} | {:error, :no_parent}
  def parent(repo, sha) do
    case run(repo, ["rev-parse", "--verify", "--quiet", {:data, sha <> "^"}]) do
      {:ok, out} -> {:ok, String.trim(out)}
      {:error, _reason} -> {:error, :no_parent}
    end
  end

  defp commits(out), do: out |> String.split("\n", trim: true) |> Enum.flat_map(&log_line/1)

  # A line that is not one of ours is skipped rather than raised on: the list is for reading,
  # and a page that shows it should not be the thing a surprise from git takes down.
  defp log_line(line) do
    with [sha, time, author, subject] <- String.split(line, "\x1f", parts: 4),
         {seconds, ""} <- Integer.parse(time),
         {:ok, at} <- DateTime.from_unix(seconds) do
      # A commit's message is whatever bytes its writer put there: git converts it to UTF-8 only
      # when the commit records its encoding. Every caller draws it or writes it to JSON.
      [
        %{
          sha: sha,
          subject: ForgeCore.Document.printable(subject),
          author: ForgeCore.Document.printable(author),
          at: at
        }
      ]
    else
      _other -> []
    end
  end

  @typedoc """
  One argument to git: a literal written at the call site, `{:data, value}` for a ref, a rev or a
  range the caller was handed, or `{:path, value}` for a path after a `--`.
  """
  @type arg :: String.t() | {:data, String.t()} | {:path, String.t()}

  @doc """
  Runs git with `args` in `dir`. Public so contexts can do the odd extra call.

  **An argument the caller was handed is marked `{:data, value}`, and is refused when it begins
  with a dash.** git reads an argument beginning with `-` as an option wherever it sits in the
  command line — `log --output=<file>` writes a file, relative to the working directory — so a
  rev that arrives from outside and starts with a dash is an arbitrary create-or-truncate as the
  platform's own user, not a lookup that misses. A page served
  `/projects/:name/repo/commits/--output=config` emptied the project's `HEAD` with one GET, and
  `--output=../../x` wrote outside the repositories directory entirely.

  The mark is on the value rather than a check inside each function because the rule has to hold
  for the *next* caller too, and because it is greppable: every value in this module that is not
  a literal carries it, so a new one that does not is visible in review. The refusal is the whole
  rule — `--end-of-options` would close the same hole, but only on the subcommands that parse it,
  and there is no position in any git command line where a leading dash is a legitimate rev or
  ref.

  **A path after `--` is `{:path, value}` and may begin with a dash**: after `--` git reads no
  options, so a file named `-dash.txt` is a path like any other and refusing it made the file
  unopenable. The mark is accepted only after a literal `--` in the same call, so a path in an
  option's place is refused as a `{:data, …}` is.

  Options: `:env` adds variables to the child's environment, and `:stderr` set to `:separate`
  keeps stderr out of the returned output — a hook's messages arrive there, and a caller that
  parses stdout must not have them mixed in. Separate is not discarded: on a failure the error
  carries stdout followed by stderr. (`Forge.Merge` reads a conflict's paths out of that text by
  their tab, wherever they sit, so the order is for a person reading it, and swapping it is an
  equivalent mutant.)

  **Separate used to mean inherited.** `System.cmd/3` cannot capture stderr apart from stdout,
  so stderr went to the platform's own, and a chat page reading the commits of a branch its
  close had deleted wrote `fatal: ambiguous argument 'refs/heads/main..refs/heads/chat/…'` into
  the server log on every render — eleven times for two chats in production. It is written to a
  file of its own now and read back.

  **Started by absolute path** (`executable/1`), and announced as `[:forge, :git, :spawn]`
  (`spawn_cmd/3`): a call is a process of its own, 3 ms of CPU before it does anything, so the
  number a question takes is what to keep down. `Forge.Git.Reader` answers many reads of files at a
  commit with one.
  """
  @spec run(String.t(), [arg()], keyword()) ::
          {:ok, String.t()} | {:error, {integer(), String.t()} | {:not_a_rev, String.t()}}
  def run(dir, args, opts \\ []) do
    # `:git_env` is empty on every node; a test that needs git to see another environment (a global
    # configuration of its own) sets it for its own processes (`ForgeTest.Config`), never the VM's.
    env =
      [{"GIT_TERMINAL_PROMPT", "0"}] ++
        Forge.Config.get_env(:git_env, []) ++ Keyword.get(opts, :env, [])

    with {:ok, argv} <- argv(args) do
      case cmd(dir, argv, env, Keyword.get(opts, :stderr)) do
        {out, 0, _err} -> {:ok, out}
        {out, code, err} -> {:error, {code, out <> err}}
      end
    end
  end

  defp argv(args) do
    args
    |> Enum.reduce_while({:ok, [], false}, fn arg, {:ok, acc, dashes?} ->
      case argument(arg, dashes?) do
        {:ok, value} -> {:cont, {:ok, [value | acc], dashes? or value == "--"}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, reversed, _dashes?} -> {:ok, Enum.reverse(reversed)}
      {:error, reason} -> {:error, reason}
    end
  end

  # One argument as git is given it, or the refusal. `dashes?` is whether a `--` came before.
  defp argument({:data, "-" <> _rest = value}, _dashes?), do: {:error, {:not_a_rev, value}}
  defp argument({:data, value}, _dashes?) when is_binary(value), do: {:ok, value}

  # A `{:data, …}` that is not a binary is the same mistake one line later: git is given a term it
  # cannot be given, and `System.cmd/3` raises rather than refusing.
  defp argument({:data, value}, _dashes?), do: {:error, {:not_a_rev, inspect(value)}}
  # A path is whatever it is, once git has been told that no option follows.
  defp argument({:path, value}, true) when is_binary(value), do: {:ok, value}
  defp argument({:path, value}, _dashes?) when is_binary(value), do: {:error, {:not_a_rev, value}}
  defp argument({:path, value}, _dashes?), do: {:error, {:not_a_rev, inspect(value)}}
  defp argument(literal, _dashes?) when is_binary(literal), do: {:ok, literal}

  @doc """
  Runs `fun` with the path of a scratch file holding `content`, and removes the file afterwards —
  the stderr of a `:separate` run, or the message of a `commit-tree`, the two places a git call
  needs a file of its own. `{:error, {:scratch_file, reason}}` when one cannot be made or cannot
  be written — never a raise, because the merge reads this and a merge that cannot write its
  message sticks its ticket with the reason.

  **Named by the OS process as well as `System.unique_integer/1`**, which is unique only within
  one BEAM: two platform nodes on a host, or two `bin/check` runs in sibling worktrees, share the
  system temp directory and are handed interleaved integers, so the same name recurs within a few
  allocations. The loser of that race found its file gone — or, where the file carries a commit
  message, wrote the other merge's text into its commit. `Forge.GitFixtures.tmp_dir/1` carries
  the pid for the same reason.

  **Created with `:exclusive`**, so a name somebody put a symlink at first is refused rather than
  followed: the name is guessable and the system temp directory is world-writable. That flag is
  an equivalent mutant — the suite cannot create the file the next call will pick, because the
  name carries a fresh `System.unique_integer/1` — so there is no test for it and none should be
  written; what is tested is the error it reports when a file cannot be made at all.
  """
  @spec with_scratch_file(String.t(), binary(), (String.t() -> result)) ::
          result | {:error, {:scratch_file, term()}}
        when result: var
  def with_scratch_file(label, content, fun) do
    path =
      Path.join(
        System.tmp_dir!(),
        "forge-#{label}-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    # **One call that writes and returns**, rather than an open and an `IO.binwrite/2`: that pair
    # *raises* where the write fails — a full temp filesystem is `** (ErlangError) :enospc` out of
    # `IO.binwrite/2` on a non-raw device — and the only caller that can fail here is the merge,
    # whose entry action runs after its transaction has committed. A raise there left a ticket in
    # its merging state reading `done` with nothing merged and no reason; `File.write/3` gives
    # back `{:error, :enospc}`, which sticks it saying so.
    case File.write(path, content, [:exclusive]) do
      :ok ->
        try do
          fun.(path)
        after
          File.rm(path)
        end

      {:error, reason} ->
        {:error, {:scratch_file, reason}}
    end
  end

  defp cmd(dir, args, env, :separate) do
    case with_scratch_file("git", "", &separated(dir, args, env, &1)) do
      # No scratch file, so there is nowhere to put the stderr: run it the other way, where git's
      # stderr goes to stdout. For eight of the ten callers that is strictly more than the
      # empty string a failed `File.read` used to give them. Two read a *position* in stdout
      # rather than all of it — `Forge.Merge`'s `merge_tree/3` takes the tree as the first line
      # and `commit_tree/5` the commit as the whole of it — so for those two a git that wrote to
      # stderr on success would be read as a bad sha. Nothing observed git doing that on a
      # successful run, and the alternative is failing a call that would have worked.
      #
      # An equivalent mutant: the label here is fixed, so the suite has no way to make this one
      # call fail to get a file while the rest of it still runs — a temp directory that has gone
      # takes the whole run with it. What the clause is for is a machine in that state, where a
      # git call that would have worked should not fail for want of somewhere to put stderr.
      {:error, {:scratch_file, _reason}} -> cmd(dir, args, env, :merged)
      result -> result
    end
  end

  defp cmd(dir, args, env, _merged) do
    {out, code} = spawn_cmd("git", args, cd: dir, stderr_to_stdout: true, env: env)
    {out, code, ""}
  end

  defp separated(dir, args, env, err) do
    # `$0` is the file and `"$@"` git's arguments, so nothing in them is read by the shell.
    {out, code} =
      spawn_cmd("sh", ["-c", ~s(exec git "$@" 2>"$0"), err | args], cd: dir, env: env)

    stderr =
      case File.read(err) do
        {:ok, text} -> text
        {:error, _reason} -> ""
      end

    {out, code, stderr}
  end
end
