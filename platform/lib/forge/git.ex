defmodule Forge.Git do
  @moduledoc """
  The platform's git operations: the one door every caller uses, and nothing else. Repositories
  are bare and owned by the platform; jobs work in worktrees checked out from them. Every question
  returns `{:ok, value}` or `{:error, reason}` and never raises on git failures.

  **A facade over `Forge.Git.Backend`** (`docs/design/testing.md` § Seams). `Forge.Git.Cli` is the
  git command line and the only implementation a release has; a test may use the in-memory
  implementation (`Forge.Git.Memory`, `test/support`) in its place. Which one answers is decided
  **by the repository**, not by the caller: a repository the in-memory implementation made is its,
  wherever the question comes from — a LiveView, a task, a process no test started — and every
  other is the command line's. Only the creation of a repository asks which implementation the
  *test* chose (`:git_backend`, set through `Forge.Config`). In a release `backend/1` is the
  command line's and nothing is looked up.

  What is not a question of forge's own — `run/3` and the helpers around the command line — is
  `Forge.Git.Cli`'s, delegated here for the callers that are not run in a test of a lower tier,
  and **`run/3` on a repository that is in memory raises**: that caller is an end-to-end test's.
  """

  alias Forge.Git.Cli

  @type repo :: String.t()
  @type sha :: String.t()
  @typedoc """
  A commit as a list of them shows it. Subject and author are made text at the source
  (`ForgeCore.Document.printable/1`), as a path is made printable: bytes that are not UTF-8 show as
  U+FFFD.
  """
  @type commit :: Forge.Git.Backend.commit()
  @type arg :: Cli.arg()

  @memory Application.compile_env(:forge, :git_memory)

  if @memory do
    @doc "The implementation that answers questions about `repo`."
    @spec backend(repo()) :: module()
    def backend(repo) when is_binary(repo),
      do: if(@memory.registered?(repo), do: @memory, else: Cli)

    def backend(_repo), do: Cli

    @doc "The implementation a *new* repository is made by, as the calling test chose."
    @spec creation_backend() :: module()
    def creation_backend, do: Forge.Config.get_env(:git_backend, Cli)
  else
    @doc false
    def backend(_repo), do: Cli
    @doc false
    def creation_backend, do: Cli
  end

  # Repositories ---------------------------------------------------------------------------------

  @doc "A new project's repository at `path`: bare, with its hooks and its default branch's first commit."
  @spec create_repository(repo(), Forge.Projects.Project.t()) :: :ok | {:error, term()}
  def create_repository(path, project), do: creation_backend().create_repository(path, project)

  @doc "Removes the repository at `path`."
  @spec drop_repository(repo()) :: :ok
  def drop_repository(path), do: backend(path).drop_repository(path)

  @doc """
  Brings the repository's hooks and the configuration they read up to date: the default branch
  `project` names, and HEAD pointing at it. Safe to repeat; the platform does it at every boot.
  """
  @spec install_hooks(repo(), Forge.Projects.Project.t()) :: :ok | {:error, term()}
  def install_hooks(repo, project), do: backend(repo).install_hooks(repo, project)

  @doc "Creates a bare repository at `path` unless one exists. It installs no hooks."
  @spec init_bare(repo()) :: :ok | {:error, term()}
  def init_bare(path), do: creation_backend().init_bare(path)

  @doc "Whether `branch` is a name git accepts for a branch."
  @spec valid_branch_name?(String.t()) :: boolean()
  def valid_branch_name?(branch), do: creation_backend().valid_branch_name?(branch)

  @doc "Makes sure `branch` exists, with an empty root commit if the repository has nothing yet."
  @spec ensure_initial_commit(repo(), String.t()) :: :ok | {:error, term()}
  def ensure_initial_commit(repo, branch), do: backend(repo).ensure_initial_commit(repo, branch)

  @doc "The empty tree, written into `repo` with `write: true`, and named."
  @spec empty_tree(repo(), keyword()) :: {:ok, sha()} | {:error, term()}
  def empty_tree(repo, opts \\ []), do: backend(repo).empty_tree(repo, opts)

  # Content at a commit --------------------------------------------------------------------------

  @doc "Resolves a ref to a commit sha."
  @spec resolve(repo(), String.t()) :: {:ok, sha()} | {:error, {:unknown_ref, String.t()}}
  def resolve(repo, ref), do: backend(repo).resolve(repo, ref)

  @doc "The content of `path` at `sha`."
  @spec show(repo(), sha(), String.t()) :: {:ok, String.t()} | {:error, :not_found}
  def show(repo, sha, path), do: backend(repo).show(repo, sha, path)

  @doc "The size in bytes of the blob at `path` in `sha`, without reading it."
  @spec blob_size(repo(), sha(), String.t()) :: {:ok, non_neg_integer()} | {:error, :not_found}
  def blob_size(repo, sha, path), do: backend(repo).blob_size(repo, sha, path)

  @doc "Whether `path` exists at `sha`."
  @spec exists?(repo(), sha(), String.t()) :: boolean()
  def exists?(repo, sha, path), do: backend(repo).exists?(repo, sha, path)

  @doc "What is directly in `dir` at `sha`, with a Git LFS pointer's size marked."
  @spec ls_dir(repo(), sha(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def ls_dir(repo, sha, dir), do: backend(repo).ls_dir(repo, sha, dir)

  @doc "What is at each of `paths` in `sha`."
  @spec ls_paths(repo(), sha(), [String.t()]) :: {:ok, [map()]} | {:error, term()}
  def ls_paths(repo, sha, paths), do: backend(repo).ls_paths(repo, sha, paths)

  @doc false
  @spec small_blobs(repo(), [sha()]) :: [sha()]
  def small_blobs(repo, shas), do: backend(repo).small_blobs(repo, shas)

  # Branch tips ----------------------------------------------------------------------------------

  @doc "Creates `branch` at `sha`. Fails if the branch exists."
  @spec create_branch(repo(), String.t(), sha()) :: :ok | {:error, term()}
  def create_branch(repo, branch, sha), do: backend(repo).create_branch(repo, branch, sha)

  @doc "Moves `branch` from `old` to `new` as a compare-and-swap."
  @spec move_branch(repo(), String.t(), sha(), sha()) :: :ok | {:error, term()}
  def move_branch(repo, branch, new, old), do: backend(repo).move_branch(repo, branch, new, old)

  @doc "Whether `branch` exists."
  @spec branch_exists?(repo(), String.t()) :: boolean()
  def branch_exists?(repo, branch), do: backend(repo).branch_exists?(repo, branch)

  @doc "Deletes `branch`; one that is not there is not an error."
  @spec delete_branch(repo(), String.t()) :: :ok | {:error, term()}
  def delete_branch(repo, branch), do: backend(repo).delete_branch(repo, branch)

  @doc "The repository's branches, by their short names, sorted."
  @spec branches(repo()) :: {:ok, [String.t()]} | {:error, term()}
  def branches(repo), do: backend(repo).branches(repo)

  @doc "Points `ref` at `sha`, creating it."
  @spec pin(repo(), String.t(), sha()) :: :ok | {:error, term()}
  def pin(repo, ref, sha), do: backend(repo).pin(repo, ref, sha)

  @doc "Whether some ref of the repository contains the commit `sha`."
  @spec reachable?(repo(), String.t()) :: boolean()
  def reachable?(repo, sha), do: backend(repo).reachable?(repo, sha)

  @doc "Pushes `refspec` into `repo` itself, as the platform's own write."
  @spec push_internal(repo(), String.t(), keyword()) :: :ok | {:error, term()}
  def push_internal(repo, refspec, opts \\ []),
    do: backend(repo).push_internal(repo, refspec, opts)

  # History --------------------------------------------------------------------------------------

  @doc "Whether `ancestor` is reachable from `descendant`."
  @spec ancestor?(repo(), String.t(), String.t()) :: boolean()
  def ancestor?(repo, ancestor, descendant),
    do: backend(repo).ancestor?(repo, ancestor, descendant)

  @doc "The best common ancestor of `a` and `b`."
  @spec merge_base(repo(), String.t(), String.t()) :: {:ok, sha()} | {:error, term()}
  def merge_base(repo, a, b), do: backend(repo).merge_base(repo, a, b)

  @doc "Commit shas on `head` since `base`, newest first."
  @spec commits_since(repo(), sha(), String.t()) :: {:ok, [sha()]} | {:error, term()}
  def commits_since(repo, base, head), do: backend(repo).commits_since(repo, base, head)

  @doc "The commits on `head` since `base`, newest first."
  @spec log(repo(), String.t(), String.t(), keyword()) :: {:ok, [commit()]} | {:error, term()}
  def log(repo, base, head, opts \\ []), do: backend(repo).log(repo, base, head, opts)

  @doc "One page of `ref`'s own history, newest first."
  @spec history(repo(), String.t(), non_neg_integer(), pos_integer(), String.t() | nil) ::
          {:ok, %{commits: [commit()], more: boolean()}} | {:error, term()}
  def history(repo, ref, skip, limit, path \\ nil)
      when is_integer(skip) and skip >= 0 and is_integer(limit) and limit > 0,
      do: backend(repo).history(repo, ref, skip, limit, path)

  @doc "The first parent of `sha`, or `{:error, :no_parent}` for a root commit."
  @spec parent(repo(), sha()) :: {:ok, sha()} | {:error, :no_parent}
  def parent(repo, sha), do: backend(repo).parent(repo, sha)

  # Changes between two commits ------------------------------------------------------------------

  @doc "The diff from `base` to `head`, as a patch. `paths` narrows it to those files."
  @spec diff(repo(), sha(), String.t(), [String.t()]) :: {:ok, String.t()} | {:error, term()}
  def diff(repo, base, head, paths \\ []), do: backend(repo).diff(repo, base, head, paths)

  @doc "Per-file line counts from `base` to `head`: `{path, added, removed}`."
  @spec diff_stat(repo(), sha(), String.t()) ::
          {:ok, [{String.t(), non_neg_integer() | :binary, non_neg_integer() | :binary}]}
          | {:error, term()}
  def diff_stat(repo, base, head), do: backend(repo).diff_stat(repo, base, head)

  @doc "The paths under `pathspec` that differ from `base` to `head`, unquoted."
  @spec changed_paths(repo(), sha(), sha(), [String.t()]) ::
          {:ok, [String.t()]} | {:error, term()}
  def changed_paths(repo, base, head, pathspec),
    do: backend(repo).changed_paths(repo, base, head, pathspec)

  @doc "The Git LFS files that changed from `base` to `head`."
  @spec lfs_changes(repo(), sha(), String.t()) ::
          {:ok, %{String.t() => {integer() | nil, integer() | nil}}} | {:error, term()}
  def lfs_changes(repo, base, head), do: backend(repo).lfs_changes(repo, base, head)

  # Merging ---------------------------------------------------------------------------------------

  @doc """
  Merges `approved` into `head` without writing a ref: `{:ok, tree}`, or `{:conflict, paths}`.
  """
  @spec merge_tree(repo(), sha(), sha()) ::
          {:ok, sha()} | {:conflict, [String.t()]} | {:error, term()}
  def merge_tree(repo, head, approved), do: backend(repo).merge_tree(repo, head, approved)

  @doc "A commit of `tree` with `parents`; `author` is `{name, email}` or nil for the platform."
  @spec commit_tree(repo(), sha(), [sha()], String.t(), {String.t(), String.t()} | nil) ::
          {:ok, sha()} | {:error, term()}
  def commit_tree(repo, tree, parents, message, author),
    do: backend(repo).commit_tree(repo, tree, parents, message, author)

  # The repository's own configuration (`git config --local`) --------------------------------

  @doc "One key of the repository's own configuration (the mirrors, the default branch)."
  @spec config_get(repo(), String.t()) :: {:ok, String.t()} | :error
  def config_get(repo, key), do: backend(repo).config_get(repo, key)

  @doc "Sets a key of the repository's own configuration; `nil` removes it, and is no error if it is not set."
  @spec config_put(repo(), String.t(), String.t() | nil) :: :ok | {:error, term()}
  def config_put(repo, key, value), do: backend(repo).config_put(repo, key, value)

  @doc "The `{key, value}` pairs whose key matches the extended regular expression, in the order set."
  @spec config_list(repo(), String.t()) :: [{String.t(), String.t()}]
  def config_list(repo, regexp), do: backend(repo).config_list(repo, regexp)

  @doc "Removes a whole section (`forge.mirror.name`); a section that is not there is no error."
  @spec config_remove_section(repo(), String.t()) :: :ok | {:error, term()}
  def config_remove_section(repo, section), do: backend(repo).config_remove_section(repo, section)

  # The command line, and what only it can do ---------------------------------------------------

  @doc """
  Runs git with `args` in `dir` (`Forge.Git.Cli.run/3`). **Raises for a repository that is in
  memory**: a caller of `run/3` needs the real thing, which is an end-to-end test's.
  """
  @spec run(String.t(), [arg()], keyword()) :: {:ok, String.t()} | {:error, term()}
  def run(dir, args, opts \\ []) do
    if backend(dir) != Cli do
      raise ArgumentError, "Forge.Git.run/3 on a repository that is in memory: #{dir}"
    end

    Cli.run(dir, args, opts)
  end

  defdelegate identity, to: Cli
  defdelegate committer_env, to: Cli
  defdelegate executable(name), to: Cli
  defdelegate spawn_cmd(name, args, opts \\ []), to: Cli
  defdelegate unquote_path(path), to: Cli
  defdelegate printable_path(path), to: Cli
  defdelegate with_scratch_file(label, content, fun), to: Cli
  defdelegate worktree_add(repo, dir, branch), to: Cli
  defdelegate worktree_reset(dir, branch), to: Cli
  defdelegate worktree_remove(repo, dir), to: Cli
end
