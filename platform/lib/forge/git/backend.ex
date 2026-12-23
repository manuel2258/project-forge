defmodule Forge.Git.Backend do
  @moduledoc """
  The questions the platform asks of a repository, as a behaviour (`docs/design/testing.md`
  § Seams). `Forge.Git` is the facade every caller uses; `Forge.Git.Cli` answers them with the git
  command line and is the only implementation a release has. A test's in-memory implementation
  (`Forge.Git.Memory`, in `test/support`) answers the same questions without a process, and **one
  contract suite runs against both** (`Forge.Git.BackendContract`), so it cannot drift from git
  without a test failing.

  The questions are at the level of forge's own — the file at a commit, the branch tips, the
  history, the changes between two commits — and never at git's command line: there is no `run/3`
  here, and a caller that needs one is a caller of `Forge.Git.Cli`, which only an end-to-end test
  may exercise.

  An in-memory implementation **refuses what it cannot answer faithfully** by raising
  `Forge.Git.Memory.Unsupported`, and never guesses; a test that needs such a case is end to end.
  """

  @type repo :: String.t()
  @type sha :: String.t()
  @type commit :: %{sha: sha(), subject: String.t(), author: String.t(), at: DateTime.t()}
  @type entry :: map()
  @typedoc "A hunk of `git diff -U0`: `{old_start, old_count, new_start, new_count}`."
  @type hunk :: {non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer()}

  @callback create_repository(repo(), Forge.Projects.Project.t()) :: :ok | {:error, term()}
  @callback drop_repository(repo()) :: :ok
  @callback init_bare(repo()) :: :ok | {:error, term()}
  @callback install_hooks(repo(), Forge.Projects.Project.t()) :: :ok | {:error, term()}
  @callback ensure_initial_commit(repo(), String.t()) :: :ok | {:error, term()}
  @callback empty_tree(repo(), keyword()) :: {:ok, sha()} | {:error, term()}
  @callback push_internal(repo(), String.t(), keyword()) :: :ok | {:error, term()}
  @callback resolve(repo(), String.t()) :: {:ok, sha()} | {:error, {:unknown_ref, String.t()}}
  @callback show(repo(), sha(), String.t()) :: {:ok, String.t()} | {:error, :not_found}
  @callback blob_size(repo(), sha(), String.t()) ::
              {:ok, non_neg_integer()} | {:error, :not_found}
  @callback exists?(repo(), sha(), String.t()) :: boolean()
  @callback create_branch(repo(), String.t(), sha()) :: :ok | {:error, term()}
  @callback move_branch(repo(), String.t(), sha(), sha()) :: :ok | {:error, term()}
  @callback branch_exists?(repo(), String.t()) :: boolean()
  @callback delete_branch(repo(), String.t()) :: :ok | {:error, term()}
  @callback branches(repo()) :: {:ok, [String.t()]} | {:error, term()}
  @callback pin(repo(), String.t(), sha()) :: :ok | {:error, term()}
  @callback reachable?(repo(), String.t()) :: boolean()
  @callback ancestor?(repo(), String.t(), String.t()) :: boolean()
  @callback merge_base(repo(), String.t(), String.t()) :: {:ok, sha()} | {:error, term()}
  @callback commits_since(repo(), sha(), String.t()) :: {:ok, [sha()]} | {:error, term()}
  @callback log(repo(), String.t(), String.t(), keyword()) :: {:ok, [commit()]} | {:error, term()}
  @callback history(repo(), String.t(), non_neg_integer(), pos_integer(), String.t() | nil) ::
              {:ok, %{commits: [commit()], more: boolean()}} | {:error, term()}
  @callback parent(repo(), sha()) :: {:ok, sha()} | {:error, :no_parent}
  @callback ls_dir(repo(), sha(), String.t()) :: {:ok, [entry()]} | {:error, term()}
  @callback ls_paths(repo(), sha(), [String.t()]) :: {:ok, [entry()]} | {:error, term()}
  @callback small_blobs(repo(), [sha()]) :: [sha()]
  @callback diff(repo(), sha(), String.t(), [String.t()], keyword()) ::
              {:ok, String.t()} | {:error, term()}
  @callback diff_stat(repo(), sha(), String.t(), keyword()) ::
              {:ok, [{String.t(), non_neg_integer() | :binary, non_neg_integer() | :binary}]}
              | {:error, term()}
  @callback hunks(repo(), sha(), String.t(), String.t()) ::
              {:ok, [hunk()]} | {:error, term()}
  @callback blob_lines(repo(), sha(), String.t(), pos_integer(), pos_integer()) ::
              {:ok, %{lines: [String.t()], more: boolean(), binary: boolean()}}
              | {:error, :not_found}
  @callback changed_paths(repo(), sha(), sha(), [String.t()], keyword()) ::
              {:ok, [String.t()]} | {:error, term()}
  @callback lfs_changes(repo(), sha(), String.t()) ::
              {:ok, %{String.t() => {integer() | nil, integer() | nil}}} | {:error, term()}
  @callback merge_tree(repo(), sha(), sha()) ::
              {:ok, sha()} | {:conflict, [String.t()]} | {:error, term()}
  @callback commit_tree(repo(), sha(), [sha()], String.t(), {String.t(), String.t()} | nil) ::
              {:ok, sha()} | {:error, term()}
  @callback valid_branch_name?(String.t()) :: boolean()
  @callback config_get(repo(), String.t()) :: {:ok, String.t()} | :error
  @callback config_put(repo(), String.t(), String.t() | nil) :: :ok | {:error, term()}
  @callback config_list(repo(), String.t()) :: [{String.t(), String.t()}]
  @callback config_remove_section(repo(), String.t()) :: :ok | {:error, term()}
end
