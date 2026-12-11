defmodule ForgeWorker.Checkout.Git do
  @moduledoc """
  **The real checkout: git.** What `ForgeWorker.Checkout` does when nothing says otherwise
  (`docs/design/testing.md` § Seams); `ForgeWorker.Checkout.Memory` is the other implementation, and
  `ForgeWorker.CheckoutContract` holds both to the same behaviour.

  The working copy a job runs in: cloned from the platform over smart HTTP with the job's own
  short-lived token, and pushed back when the job ends.

  This is the worker's git, not the platform's. It lives here rather than in the platform because
  the worker tier runs on a different machine, where a local worktree of the platform's bare
  repository is not available and this module is the whole of what changes: nothing.

  The credential never reaches argv. git is run with a `credential.helper` that prints
  `$FORGE_GIT_TOKEN`, and the variable is passed through git's own process environment only, which
  no other user can read — never an argument.

  **Git runs as whoever `as` says, and in a job's worktree that is the job's user.** A
  repository's hooks and configuration are programs — a `pre-commit`, a `core.fsmonitor` — and
  git runs them as whoever runs git; the job's user can write every one of them. So every
  function that runs git in a checkout takes `as` (`ForgeWorker.Slice.as_user/1`), and the one
  command that runs as the worker itself is the clone into an empty directory, which nothing of
  a job has touched (`docs/design/worker-tier.md` § The job slice).

  **Git LFS is on for every call here** (`docs/design/git-hosting.md` § The job's own git): the
  filters are `required`, so a download that fails fails the clone, the reset or the checkout rather
  than leaving pointer stubs in the tree; a `.lfsconfig` the repository carries cannot say otherwise,
  because the settings are on git's own command line and `lfs.url` and `lfs.pushurl` — both, because
  `.lfsconfig`'s `pushurl` beats a local `url` for uploads — are pinned to the platform's endpoint
  whenever the call knows the platform's URL; and `GIT_LFS_SKIP_SMUDGE` in the worker's environment
  is not passed on. The credential helper answers one host, the platform's, so an LFS endpoint an
  agent configures itself is handed no token.

  See `docs/design/git-hosting.md`.
  """

  @behaviour ForgeWorker.Checkout

  alias ForgeWorker.Job.Steps

  require Logger

  @windows_pins [
    {"core.autocrlf", "false"},
    {"core.longpaths", "true"},
    {"core.quotepath", "false"}
  ]

  # The filters are the ones `git lfs install` writes, on the command line so that a checkout whose
  # own config says something else — a template from before, a seed — is held to these. Nothing here
  # tells git-lfs to skip a download or to forgive one.
  @lfs [
    "-c",
    "filter.lfs.process=git-lfs filter-process",
    "-c",
    "filter.lfs.clean=git-lfs clean -- %f",
    "-c",
    "filter.lfs.smudge=git-lfs smudge -- %f",
    "-c",
    "filter.lfs.required=true",
    "-c",
    "lfs.skipdownloaderrors=false",
    "-c",
    "lfs.fetchinclude=",
    "-c",
    "lfs.fetchexclude=",
    "-c",
    "lfs.locksverify=false"
  ]

  # What the platform's host is allowed to look like where it is written into a shell: a name or an
  # address — letters, digits, `.`, `-` and `_` (a Docker service name has one), or a bracketed IPv6
  # literal — and an optional port, and nothing a shell reads as anything else. The script writes it
  # inside double quotes, which a bracket needs: unquoted, `[fd00::1]` is a pattern.
  @hostport ~r{\A(https?)://(?:[^/@]*@)?((?:\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9._-]+)(?::[0-9]+)?)(?:/|\z)}

  @type opts :: [
          dir: String.t(),
          url: String.t(),
          branch: String.t(),
          token: (-> String.t()),
          resume: boolean(),
          clean: boolean(),
          identity: {String.t(), String.t()},
          default: String.t() | nil,
          as: ForgeWorker.Slice.as()
        ]

  @doc """
  Makes `dir` a checkout of `branch`.

  A first run clones. A later one fetches; unless it is resuming an interrupted run, it also
  resets the working tree to the branch head and removes what is not tracked, so a cold start
  never inherits a dead run's uncommitted work. Ignored files are left alone, so a build
  directory survives.

  `clean: false` keeps the untracked files as well, which is what a worktree freshly snapshotted
  from a seed needs: it has nothing a dead run left in it, and what it does have beside the
  checkout is the warm build directory the seed exists to carry
  (`docs/design/worker-tier.md` § Volumes and the seed). A build directory that is *not* in
  `.gitignore` would otherwise be deleted by the one command meant to protect the run from a
  predecessor it never had.

  **It also takes the run's lease** (`lease/3`): the commit it fetched, kept in a ref of the
  checkout. A resume that already has one keeps it; a clone and every other start take the fetch.

  `as` runs git in a checkout that is already there, and the checkout must already be the job's
  user's. A clone is the worker's own — into an empty directory nothing of a job has touched,
  whether the caller made it or git does — and the caller gives it to the user afterwards.

  `default` names the project's default branch, for an integrating job or a conversation: it is
  fetched as well, on every run, into `origin/<default>`, so the run can merge it
  (`docs/design/job-prompt.md` § Integrating the default branch,
  `docs/design/conversations.md` § Commits). Fetching is all: the job's token still writes nothing
  but its own branch.
  """
  @spec ensure(opts()) :: :ok | {:error, term()}
  def ensure(opts) do
    dir = Keyword.fetch!(opts, :dir)

    if File.dir?(Path.join(dir, ".git")) do
      refresh(dir, opts)
    else
      clone(dir, opts)
    end
  end

  @doc """
  Points the checkout's `origin` at `url`, whatever it was pointing at before.

  A seed was cloned from wherever it was built, which is not necessarily where this job fetches
  from — a different host, a different platform address — so the remote is set rather than
  trusted. A checkout with no origin at all still ends up with one.
  """
  @spec remote(String.t(), String.t(), ForgeWorker.Slice.as()) :: :ok | {:error, term()}
  def remote(dir, url, as) do
    case git(dir, ["remote", "set-url", "origin", url], as: as) do
      {:ok, _out} ->
        :ok

      {:error, _reason} ->
        with {:ok, _out} <- git(dir, ["remote", "add", "origin", url], as: as), do: :ok
    end
  end

  @doc """
  Stages everything the run did as one change on top of `base` and commits it, saying whether
  there was anything to commit.

  **`base` is the run's lease** (`lease/3`), the commit it fetched or last pushed, or the branch's
  head when the run's own history held it and it builds on the lease (`adopt/1`), and not
  `origin/<branch>`, which an agent's own `git fetch` moves: staged onto that, the squash would
  revert whatever the fetch brought.

  The reset is what makes this a squash rather than an append, and it is not optional: an agent
  that used git itself — which Claude Code does — leaves its work in commits, so `git add -A`
  finds nothing staged, nothing is committed, and a converged job's changes never leave the
  machine. `decisions.md` asks for one commit per run rather than an agent's keystrokes, and
  this is where that happens.

  **`keep` names a branch the run may have merged** — an integrating job's or a conversation's
  `origin/<default>`. When
  the run's head contains history of it that `base` does not — their merge base is no ancestor of
  `base` — that merge base is the squashed commit's second parent, so the squash keeps the merge:
  one parent would put the merged tree on the branch while losing that the default branch was
  merged, and the next `merge-tree` would start from the old merge base and find the same conflict
  (`docs/design/git-hosting.md` § Non-fast-forward on a ticket branch). The merge base and not
  `keep` itself, because a run resumed after the default branch moved has fetched a newer head
  than the one it merged. `base` stays the first parent whatever the
  run did, so a run that rebased instead of merging still leaves the commit before it an ancestor.

  **A conflict the run left in the tree is dealt with before the reset**, which git refuses
  outright while one is open — the squash used to die on it with the run's work neither committed
  nor explained (ticket 11). See `settle/4`: resolved — staged, as git asks, and carrying no
  conflict marker anywhere a run that merged would commit one — a merge is committed, so
  `merged/4` sees the default branch in the run's history as it would have. Unresolved,
  `{:error, {:merge_unresolved, paths}}`, and nothing is staged, committed or reset.
  """
  @spec squash(String.t(), String.t(), String.t(), ForgeWorker.Slice.as(), keyword()) ::
          {:ok, boolean()} | {:error, term()}
  def squash(dir, base, message, as, opts \\ []) do
    keep = Keyword.get(opts, :keep)

    with :ok <- settle(dir, base, keep, as),
         {:ok, merged} <- merged(dir, base, keep, as),
         {:ok, _out} <- git(dir, ["reset", "--soft", base], as: as),
         {:ok, _out} <- git(dir, ["add", "-A"], as: as) do
      commit(dir, base, merged, message, as)
    end
  end

  # **Leaves the tree in a state `reset --soft` will accept, or refuses to touch it.**
  #
  # git refuses the reset on `is_merge() || unmerged_cache()` (`builtin/reset.c`), so both halves
  # are asked, and the sequencer's own state with them: a conflicted cherry-pick, rebase or revert
  # has no `MERGE_HEAD` and dies on the reset just the same, with the bare git error ticket 11 is
  # about.
  #
  # **An unresolved conflict is one the index still holds both sides of.** That is git's own
  # record, the thing the reset refuses on, and the only question that has an answer for every
  # path: resolving means editing *and* `git add`, which is what `git status` tells the agent to
  # do. **An edit left unstaged is not a resolution here**, deliberately — judging the content
  # instead needs a model the operation does not have for every path git will not show as text (a
  # binary conflict, a `-diff` or `binary` attribute), and reaches into files no conflict touched.
  # The cost is a run refused for a `git add` it did not do; the tree is untouched, so a
  # conversation's next turn can stage it, and the paths are named either way.
  #
  # **A tree carrying conflict markers is refused as well**, because `git add` on a conflicted
  # path clears the index's record without resolving anything: staging the markers and stopping is
  # the commonest reflex there is, and committing that put `<<<<<<< HEAD` on the branch *as the
  # merge's resolution*, second parent and all, which is the loss ticket 11 exists to stop made
  # permanent. **Asked whenever the run has a conflict open or a merge this squash will keep** —
  # the second half because `git commit` is what closes an operation, so an agent that committed
  # its markers leaves nothing open, and the worst case would be the one case never looked at.
  # Outside both it is not asked, so a repository whose own files show a conflict — a design note
  # about one — is asked about while it resolves or merges, and not on every run.
  defp settle(dir, base, keep, as) do
    case unmerged?(dir, as) do
      {:ok, false} -> settle(dir, base, keep, as, operation(dir, as))
      {:ok, true} -> unresolved(dir, as)
      {:error, reason} -> {:error, reason}
    end
  end

  defp settle(dir, base, keep, as, operation) do
    with {:ok, keeping?} <- keeping?(dir, base, keep, as, operation),
         :ok <- unmarked(dir, as, operation != :none or keeping?) do
      commit_merge(dir, as, operation)
    end
  end

  # Whether this squash would keep a merge as a second parent, which is the other reason to ask
  # for markers. Asked only when nothing is open, because an open operation opens that gate by
  # itself; `merged/4` is asked again after `settle/4` because committing the merge is what makes
  # it findable at all.
  defp keeping?(_dir, _base, _keep, _as, operation) when operation != :none, do: {:ok, true}

  defp keeping?(dir, base, keep, as, _none) do
    with {:ok, merged} <- merged(dir, base, keep, as), do: {:ok, merged != nil}
  end

  defp unmarked(_dir, _as, false), do: :ok

  defp unmarked(dir, as, true) do
    case marked?(dir, as) do
      {:ok, false} -> :ok
      {:ok, true} -> marked(dir, as)
      {:error, reason} -> {:error, reason}
    end
  end

  defp unresolved(dir, as) do
    with {:ok, paths} <- unmerged_paths(dir, as), do: {:error, {:merge_unresolved, paths}}
  end

  defp marked(dir, as) do
    with {:ok, paths} <- marked_paths(dir, as), do: {:error, {:merge_unresolved, paths}}
  end

  # The merge is committed because that commit is what `merged/4` reads the merged history from,
  # and what `reset --soft` needs gone. Nothing is staged first: `settle/5` is only reached with an
  # index that has nothing unmerged in it, so the resolution is already in there.
  defp commit_merge(dir, as, :merge) do
    with {:ok, _out} <- git(dir, ["commit", "--no-edit", "--quiet"], as: as), do: :ok
  end

  # A cherry-pick, a rebase or a revert has no second parent to keep, so an index with nothing
  # unmerged in it is the whole of what the reset needs from it; their own state is the agent's
  # business. Committing for these as well would be an **equivalent mutant** — the squash throws
  # that commit's tree away with its own `reset --soft` and keeps no second parent for it — so no
  # test can tell, and none should be written for it.
  defp commit_merge(_dir, _as, _sequencer), do: :ok

  # Which operation the tree is in the middle of. A merge is apart from the other three because it
  # is the only one with a second parent to keep.
  #
  # **A rebase is asked for by its directory, not by `REBASE_HEAD`.** That ref outlives the rebase:
  # `git rebase --continue` finishes, `git status` says the branch is clean, and the ref is still
  # there — `reset --soft` clears `CHERRY_PICK_HEAD` and `REVERT_HEAD` but not that one. Asking it
  # said an operation was open for the rest of a worktree's life, which for a conversation is
  # every remaining turn: one file carrying all three markers — a `mergetool` `.orig`, a note about
  # a conflict — and nothing would ever be committed again. `.git/rebase-merge` and
  # `.git/rebase-apply` are git's own in-progress test (`wt_status_get_state`), and they go when
  # the rebase does.
  @sequencer ["CHERRY_PICK_HEAD", "REVERT_HEAD"]

  defp operation(dir, as) do
    cond do
      head?(dir, as, "MERGE_HEAD") -> :merge
      Enum.any?(@sequencer, &head?(dir, as, &1)) -> :sequencer
      rebasing?(dir, as) -> :sequencer
      true -> :none
    end
  end

  defp head?(dir, as, ref),
    do: match?({:ok, _sha}, git(dir, ["rev-parse", "-q", "--verify", ref], as: as))

  # The paths are git's own, from `--git-path`; the stat is the worker's, and it is the one thing
  # here that runs no program the job's user could have written, which is what `as` is for
  # everywhere else.
  defp rebasing?(dir, as) do
    case git(dir, ["rev-parse", "--git-path", "rebase-merge", "--git-path", "rebase-apply"],
           as: as
         ) do
      {:ok, out} ->
        out |> String.split("\n", trim: true) |> Enum.any?(&File.dir?(Path.expand(&1, dir)))

      {:error, _reason} ->
        false
    end
  end

  # **A verdict is an exit status; a name is for the message.** `git/3` folds stderr into stdout,
  # so whatever git chatters — a `core.fsmonitor` that writes there, a file in the tree it cannot
  # stat — arrives mixed into the answer. An exit status cannot be polluted that way, so every
  # decision below is one, and the names are read out of the same output only for the reason a
  # person reads: a line git wrote to stderr costs a name there and can change nothing else.
  defp unmerged?(dir, as) do
    case git(dir, ["diff", "--quiet", "--diff-filter=U"], as: as) do
      {:ok, _none} -> {:ok, false}
      {:error, {1, _some}} -> {:ok, true}
      {:error, reason} -> {:error, reason}
    end
  end

  # **All three of git's markers, in one file**: a single line of seven `=` is a Markdown heading
  # underline, and refusing a run for one would lose a turn's work over a file nothing conflicted
  # in. Asked of the worktree *and* its untracked files, which is what `add -A` will stage and so
  # the bytes the commit would carry — `git mergetool` leaves its `.orig` untracked, and a path
  # staged as deleted is still on disk.
  #
  # **`-G` because the dialect would otherwise be the repository's to choose.** `grep.patternType`
  # is read from a config the job's user writes, and `fixed` turns every pattern here into a
  # literal — `^` included — so nothing matched and a conflicted tree was called resolved. A value
  # git itself refuses still fails the run, which is a refusal that says why rather than a pass.
  # Nothing else is passed: `-a` *looked* load-bearing and is not, because `-l` lists a binary file
  # it matched either way — what would hide a path is `-I`, and that is not passed.
  @markers ["-e", "^<<<<<<< ", "-e", "^=======", "-e", "^>>>>>>> "]
  @grep ["grep", "-G", "--untracked", "--all-match"]

  defp marked?(dir, as) do
    case git(dir, @grep ++ ["--quiet"] ++ @markers, as: as) do
      {:ok, _found} -> {:ok, true}
      {:error, {1, _none}} -> {:ok, false}
      {:error, reason} -> {:error, reason}
    end
  end

  # Sorted, which **no test can tell** from its absence: `git grep` has printed these in byte
  # order in every arrangement tried — tracked beside untracked, upper case beside lower — so it
  # is an equivalent mutant. It stays because the order a person reads should not rest on that,
  # and because the list beside it is sorted for a reason that is written down.
  defp marked_paths(dir, as) do
    with {:ok, out} <- git(dir, @grep ++ ["-l", "-z"] ++ @markers, as: as) do
      {:ok, out |> records() |> Enum.filter(&path?/1) |> Enum.sort()}
    end
  end

  # One path per conflict, out of the three stages the index holds it at. `-z`, because `ls-files`
  # quotes a path with a newline in it otherwise and this one is printed for a person to read. The
  # sort here *is* an equivalent mutant — the index is ordered by path, byte for byte as
  # `Enum.sort/1` is — and it stays so that both lists read the same way.
  @stage ~r/\A\d+ [0-9a-f]+ [123]\t(?<path>.+)\z/s

  defp unmerged_paths(dir, as) do
    with {:ok, out} <- git(dir, ["ls-files", "-z", "--unmerged"], as: as) do
      {:ok, out |> records() |> Enum.flat_map(&stage_path/1) |> Enum.uniq() |> Enum.sort()}
    end
  end

  defp records(out), do: String.split(out, <<0>>, trim: true)

  defp stage_path(record), do: Regex.run(@stage, record, capture: ["path"]) || []

  # A path git printed, as against a line it chattered into the same stream: `-z` ends a path with
  # a NUL and nothing else, so a record carrying a newline is not one.
  defp path?(record), do: record != "" and not String.contains?(record, "\n")

  # The commit to keep as a second parent, or nil: the newest of `keep`'s history the run's head
  # contains, when `base` does not contain it. Asked before the reset, while `HEAD` is the run's.
  defp merged(_dir, _base, nil, _as), do: {:ok, nil}

  defp merged(dir, base, keep, as) do
    case git(dir, ["merge-base", "HEAD", keep], as: as) do
      {:ok, out} ->
        sha = String.trim(out)
        if ancestor?(dir, sha, base, as), do: {:ok, nil}, else: {:ok, sha}

      # `keep` not fetched, or nothing in common with the run: nothing of it to keep. No test reaches
      # it, and failing here instead is an equivalent mutant: `keep` is set only for a checkout
      # whose `ensure/1` fetched it, and a ticket branch is cut from the branch it names.
      {:error, _none} ->
        {:ok, nil}
    end
  end

  # Exit 0 only: 1 is "not an ancestor", 128 a sha the checkout has not got — which is how `adopt/1`
  # refuses a commit the run never saw.
  defp ancestor?(dir, ancestor, of, as),
    do: match?({:ok, _out}, git(dir, ["merge-base", "--is-ancestor", ancestor, of], as: as))

  # With a merged commit, always a commit, and written with both parents: the merge is the point
  # even when the tree it leaves is the one `base` had.
  defp commit(dir, _base, nil, message, as), do: commit(dir, message, as)

  defp commit(dir, base, merged, message, as) do
    with {:ok, tree} <- git(dir, ["write-tree"], as: as),
         {:ok, sha} <-
           git(
             dir,
             ["commit-tree", String.trim(tree), "-p", base, "-p", merged, "-m", message],
             as: as
           ),
         {:ok, _out} <- git(dir, ["reset", "--soft", String.trim(sha)], as: as) do
      {:ok, true}
    end
  end

  # A non-zero status from `diff --cached --quiet` means something is staged, which is the only
  # reason to make a commit at all.
  defp commit(dir, message, as) do
    case git(dir, ["diff", "--cached", "--quiet"], as: as) do
      {:ok, _out} ->
        {:ok, false}

      {:error, _reason} ->
        with {:ok, _out} <- git(dir, ["commit", "--quiet", "-m", message], as: as),
             do: {:ok, true}
    end
  end

  @doc """
  The sha this run holds the branch at: what it fetched and reset to, its own last successful
  push (`push/1`), or the branch's head when the run's own history held it and it builds on the
  lease (`adopt/1`) — the commit `squash/5` stages onto, and what a push expects the platform's
  branch still to be (`docs/design/worker-channel.md` § Protocol 17).

  **Kept in a ref of the checkout's own**, `refs/forge/lease/<branch>`, so that a resume on the same
  worktree has the one it started with, and a fresh clone has the one it fetched. It is not
  `origin/<branch>`, which the agent's own `git fetch` moves: a squash reset onto that would
  silently revert whatever the fetch brought. A checkout from before the ref existed falls back to
  `origin/<branch>`.
  """
  @spec lease(String.t(), String.t(), ForgeWorker.Slice.as()) ::
          {:ok, String.t()} | {:error, term()}
  def lease(dir, branch, as) do
    case held(dir, branch, as) do
      {:ok, sha} -> {:ok, sha}
      :none -> rev(dir, "refs/remotes/origin/" <> branch, as)
    end
  end

  defp held(dir, branch, as) do
    args = ["rev-parse", "--verify", "--quiet", lease_ref(branch) <> "^{commit}"]

    case git(dir, args, as: as) do
      {:ok, out} -> {:ok, String.trim(out)}
      {:error, _none} -> :none
    end
  end

  defp lease_ref(branch), do: "refs/forge/lease/" <> branch

  defp set_lease(dir, branch, rev, opts) do
    with {:ok, sha} <- rev(dir, rev, Keyword.fetch!(opts, :as)),
         {:ok, _out} <- git(dir, ["update-ref", lease_ref(branch), sha], opts),
         do: :ok
  end

  @doc """
  Takes the platform's branch head as the run's lease **when the run's own history holds it and
  builds on the lease**, and says which sha the lease is now.

  The job token may write the branch, and an agent that runs `git push` itself moves it without
  moving the lease (`set_lease/4` is written only by the worker's own fetch and push). Left alone,
  the squash would sit on the old lease, a sibling of the agent's push, and `push/1` would take the
  branch for moved by somebody else. So the branch is asked for (`git ls-remote`, the same lookup
  `push/1` makes when it is refused) and, when it is not at the lease, `git merge-base
  --is-ancestor` asks the checkout two things: that the run's `HEAD` — before the squash — already
  contains it, **and that it contains the lease**, so the branch is the lease plus commits the run
  holds. If so the run put it there (or merged what somebody pushed on top of the lease), and the
  lease moves to it; the squash then stacks on it and the push fast-forwards it.

  **A commit somebody else pushed is not adopted**: it is not in the run's history, or it is not
  even an object of this checkout (`--is-ancestor` fails, as it does for a sha it has never
  seen), and the lease stays where it was, so `push/1` still refuses and keeps the work aside.
  **Nor is a rewind**: a person who force-pushed the branch back leaves a commit that is an
  ancestor of the lease and so of `HEAD`, which the first question alone would take for the run's
  own and push the removed commits back on top of. The second question refuses it, and with it any
  branch whose history no longer contains the lease (an agent's own force-push of rewritten
  history): that is kept aside, which is safe.
  The question is git's own, asked in the repository the squash runs in; a string comparison with
  the lease would not be it. Call this **before** `squash/5`, while `HEAD` is still the run's.

  `opts` takes what `push/1` does: `:dir`, `:branch`, `:as`, and `:url` and `:token` for the lookup.
  Returns the lease, which is the one `lease/3` now gives. A lookup that cannot be made is the
  error git gave.
  """
  @spec adopt(opts()) :: {:ok, String.t()} | {:error, term()}
  def adopt(opts) do
    dir = Keyword.fetch!(opts, :dir)
    branch = Keyword.fetch!(opts, :branch)
    as = Keyword.fetch!(opts, :as)

    with {:ok, lease} <- lease(dir, branch, as),
         {:ok, remote} <- remote_head(dir, branch, opts) do
      # `remote != lease` only saves a write where the lease ref exists (every checkout this worker
      # made): dropped, the lease is set to the sha it already holds. Not claimed equivalent for a
      # checkout from before the ref, whose lease is `origin/<branch>`: there it would pin the ref.
      if is_binary(remote) and remote != lease and ancestor?(dir, remote, "HEAD", as) and
           ancestor?(dir, lease, remote, as),
         do: take(dir, branch, remote, opts),
         else: {:ok, lease}
    end
  end

  defp take(dir, branch, remote, opts) do
    with :ok <- set_lease(dir, branch, remote, opts), do: {:ok, remote}
  end

  @doc """
  Pushes the checkout's current commit onto its branch, **if the branch is still where this run
  holds it** (`lease/3`): `--force-with-lease` with the lease named, so a job may squash and still
  never overwrite a commit somebody else put there.

  A push that went through moves the lease to what was pushed, and returns `:ok`. One the platform
  refused, whose branch is no longer at the lease (`git ls-remote` says so — a refusal for any
  other reason is returned as the error it is), writes nothing to the branch: the run's commit is
  pushed to `refs/forge/kept/<job_id>` instead, where the platform holds it, and
  `{:moved, %{"lease" => sha, "kept" => sha, "remote" => sha | nil}}` says where everything is —
  `remote` being the branch as it stands now.

  **The LFS objects go first**, by `git lfs push origin HEAD` — not by the `pre-push` hook, which an
  agent may have removed — so the platform's guard finds every object a commit names
  (`docs/design/git-hosting.md` § `pre-receive`). `opts` takes `:job_id`, which names the kept ref.
  """
  @spec push(opts()) :: :ok | {:moved, %{String.t() => String.t() | nil}} | {:error, term()}
  def push(opts) do
    dir = Keyword.fetch!(opts, :dir)
    branch = Keyword.fetch!(opts, :branch)
    as = Keyword.fetch!(opts, :as)
    target = "HEAD:refs/heads/" <> branch

    with {:ok, lease} <- lease(dir, branch, as),
         {:ok, head} <- head(dir, as),
         {:ok, _out} <- git(dir, ["lfs", "push", "origin", "HEAD"], opts) do
      args = ["push", "--porcelain", "--force-with-lease=refs/heads/#{branch}:#{lease}"]

      case git(dir, args ++ ["origin", target], opts) do
        {:ok, _out} -> set_lease(dir, branch, head, opts)
        {:error, reason} -> refused(dir, branch, {lease, head}, reason, opts)
      end
    end
  end

  # Whether the platform's branch has left the lease, which `--porcelain` says as `[rejected]` and
  # `ls-remote` confirms: a rejection for another reason (a hook, a token) leaves the branch where
  # it was, and that error is returned as it came. `[rejected]` is git's own word in porcelain
  # output, not a translated sentence.
  defp refused(dir, branch, {lease, head}, {_code, out} = reason, opts) when is_binary(out) do
    with true <- String.contains?(out, "[rejected]"),
         {:ok, remote} <- remote_head(dir, branch, opts),
         true <- remote != lease do
      keep(dir, {lease, head, remote}, opts)
    else
      _not_moved -> {:error, reason}
    end
  end

  defp refused(_dir, _branch, _shas, reason, _opts), do: {:error, reason}

  # The line for exactly this ref: git folds its own chatter into the same output, and a bare
  # `ls-remote` pattern matches by suffix.
  defp remote_head(dir, branch, opts) do
    ref = "refs/heads/" <> branch

    with {:ok, out} <- git(dir, ["ls-remote", "origin", ref], opts) do
      {:ok,
       out
       |> String.split("\n", trim: true)
       |> Enum.find_value(fn line ->
         case String.split(line, "\t") do
           [sha, ^ref] -> sha
           _other -> nil
         end
       end)}
    end
  end

  # The job's work, under a name of its own and never the branch's. Forced, because a resumed run
  # that moved again keeps what it has now over what it kept before. The id is a name in a refspec,
  # so it is matched rather than trusted.
  defp keep(dir, {lease, head, remote}, opts) do
    job_id = Keyword.get(opts, :job_id)

    if is_binary(job_id) and Regex.match?(~r/\A[0-9A-Za-z-]+\z/, job_id) do
      with {:ok, _out} <-
             git(dir, ["push", "--porcelain", "--force", "origin", kept_target(job_id)], opts) do
        {:moved, %{"lease" => lease, "kept" => head, "remote" => remote}}
      end
    else
      {:error, {:not_a_job, job_id}}
    end
  end

  defp kept_target(job_id), do: "HEAD:refs/forge/kept/" <> job_id

  @doc """
  Puts the checkout on `sha`, detached, with the working tree reset to it and the untracked files
  kept — what a command runs against (`docs/design/commands.md` § The ensured commit). The commit
  is on the branch `ensure/1` fetched, because the job that invoked it pushed it there before it
  parked; a sha the fetch did not bring is refused rather than looked for elsewhere. `opts` takes
  `:as`, and `:token` and `:url` for the LFS objects the checkout downloads.
  """
  @spec detach(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def detach(dir, sha, opts) do
    if Regex.match?(~r/\A[0-9a-f]{40}\z/, sha),
      do: timed(opts, "reset", fn -> checkout_detached(dir, sha, opts) end),
      else: {:error, {:not_a_commit, sha}}
  end

  defp checkout_detached(dir, sha, opts) do
    with {:ok, _out} <- git(dir, ["checkout", "--quiet", "--detach", sha], opts),
         {:ok, _out} <- git(dir, ["reset", "--quiet", "--hard", sha], opts) do
      :ok
    end
  end

  @doc """
  What git ignores in the checkout, at the topmost level it does: `{:ok, [{path, :dir | :file}]}`,
  each path relative to `dir` with a folder's trailing slash taken off and said as `:dir`
  (`docs/design/worker-tier.md` § Looking into a copy, folder sizes at keep).

  **`status --porcelain=v1 --ignored=matching --untracked-files=all -z`**, keeping the `!!` records:
  it lists `target/` and `platform/_build/` as folders and a loose `src/m.o` as a file. The
  traditional mode would name `platform/` for a folder holding one ignored directory among tracked
  files, which is not where the gigabytes are. `as` is the job's user, because git never runs as
  root in a tree a job wrote; call this before the tree is handed back. `--no-optional-locks` keeps
  it from writing the index.
  """
  @spec ignored(String.t(), ForgeWorker.Slice.as()) ::
          {:ok, [{String.t(), :dir | :file}]} | {:error, term()}
  def ignored(dir, as) do
    args = [
      "--no-optional-locks",
      "status",
      "--porcelain=v1",
      "--ignored=matching",
      "--untracked-files=all",
      "-z"
    ]

    with {:ok, out} <- git(dir, args, as: as) do
      {:ok,
       for "!! " <> path <- String.split(out, <<0>>, trim: true), path != "" do
         if String.ends_with?(path, "/"),
           do: {String.trim_trailing(path, "/"), :dir},
           else: {path, :file}
       end}
    end
  end

  @doc "The commit the checkout is on."
  @spec head(String.t(), ForgeWorker.Slice.as()) :: {:ok, String.t()} | {:error, term()}
  def head(dir, as), do: rev(dir, "HEAD", as)

  @doc "The commit `ref` names in this checkout."
  @spec rev(String.t(), String.t(), ForgeWorker.Slice.as()) ::
          {:ok, String.t()} | {:error, term()}
  def rev(dir, ref, as) do
    with {:ok, out} <- git(dir, ["rev-parse", ref], as: as), do: {:ok, String.trim(out)}
  end

  # The worker's own, and the only git that is: `dir` is empty where it exists at all — the
  # caller's own volume, made for this clone — so there is no hook or configuration in it that
  # anybody but git wrote. `as` is dropped rather than used: the job's user cannot write the
  # directory the clone is made in.
  defp clone(dir, opts) do
    url = Keyword.fetch!(opts, :url)
    branch = Keyword.fetch!(opts, :branch)
    File.mkdir_p!(Path.dirname(dir))
    opts = Keyword.put(opts, :as, &worker/2)

    args = ["clone", "--quiet", "--branch", branch, "--single-branch", url, dir]

    with {:ok, _out} <- timed(opts, "fetch", fn -> git(Path.dirname(dir), args, opts) end),
         :ok <- identity(dir, opts),
         :ok <- configure(dir, opts),
         :ok <- set_lease(dir, branch, "HEAD", opts) do
      timed(opts, "fetch", fn -> fetch_default(dir, opts) end)
    end
  end

  # `opts[:steps]` (`ForgeWorker.Job.Steps`) times what a command's run spends here: the fetches
  # under `fetch` and the checkout, reset and clean under `reset`. Nothing for a job that passes
  # none, which is every agent and conversation.
  defp timed(opts, name, fun), do: Steps.time(Keyword.get(opts, :steps), name, fun)

  defp refresh(dir, opts) do
    branch = Keyword.fetch!(opts, :branch)

    with {:ok, _out} <-
           timed(opts, "fetch", fn -> git(dir, ["fetch", "--quiet", "origin", branch], opts) end),
         :ok <- identity(dir, opts),
         :ok <- configure(dir, opts),
         :ok <- timed(opts, "reset", fn -> reset_unless_resuming(dir, branch, opts) end),
         :ok <- lease_fetched(dir, branch, opts) do
      # Last, because it writes FETCH_HEAD too, and the reset is to the branch's.
      timed(opts, "fetch", fn -> fetch_default(dir, opts) end)
    end
  end

  defp reset_unless_resuming(dir, branch, opts) do
    if Keyword.get(opts, :resume, false),
      do: :ok,
      else: reset(dir, branch, Keyword.get(opts, :clean, true), opts)
  end

  # **What the run starts from, kept**: a resume that has a lease of its own keeps it — it is the
  # commit that run's own push left, or fetched, and a branch that has moved since is exactly what
  # the push must notice. Anything else takes what was just fetched, which is also what the reset
  # put the tree on. Before `fetch_default/2`, which overwrites FETCH_HEAD.
  defp lease_fetched(dir, branch, opts) do
    if Keyword.get(opts, :resume, false) and
         match?({:ok, _sha}, held(dir, branch, Keyword.fetch!(opts, :as))),
       do: :ok,
       else: set_lease(dir, branch, "FETCH_HEAD", opts)
  end

  # `-B` rather than a bare reset: a snapshot of a seed is on whatever commit the seed was
  # built at, and often not on this branch at all.
  #
  # **These two download LFS objects** — the smudge runs on every path whose attributes say `lfs` —
  # so they carry the token and the endpoint, as a fetch does.
  #
  # **`-f` when cleaning**, because the tree may be a command's copy, which a script has edited: a
  # plain `checkout -B` refuses to overwrite a tracked file the script changed that the branch has
  # changed since, or an untracked file the branch now adds, and the whole copy was thrown away for
  # it. The `reset --hard` and `clean` that follow discard those edits anyway; a caller that keeps
  # untracked files (`clean: false`) keeps the plain checkout. A worktree a dead run left (`Workspace.prepare/3`)
  # is forced the same way, where a dirty one used to make the checkout refuse.
  defp reset(dir, branch, clean?, opts) do
    force = if clean?, do: ["-f"], else: []

    with {:ok, _out} <-
           git(dir, ["checkout", "--quiet"] ++ force ++ ["-B", branch, "FETCH_HEAD"], opts),
         {:ok, _out} <- git(dir, ["reset", "--quiet", "--hard", "FETCH_HEAD"], opts),
         {:ok, _out} <- maybe_clean(dir, clean?, opts) do
      :ok
    end
  end

  # Into `origin/<default>` and nowhere else, by an explicit refspec: the clone is single-branch,
  # so nothing configured would fetch it. The name becomes part of a refspec, so it is matched
  # rather than trusted — a `:` in it would name a second ref to write.
  defp fetch_default(dir, opts) do
    case Keyword.get(opts, :default) do
      nil -> :ok
      branch -> fetch_default(dir, branch, branch_name?(branch), opts)
    end
  end

  defp fetch_default(dir, branch, true = _name?, opts) do
    refspec = "+refs/heads/#{branch}:refs/remotes/origin/#{branch}"
    with {:ok, _out} <- git(dir, ["fetch", "--quiet", "origin", refspec], opts), do: :ok
  end

  defp fetch_default(_dir, branch, false = _name?, _opts), do: {:error, {:not_a_branch, branch}}

  # `..` is refused here and by git, which will not fetch into a ref named with one, so dropping
  # this half is an equivalent mutant no test can tell; it stays so the refusal is ours and says so.
  defp branch_name?(name),
    do: Regex.match?(~r{^[A-Za-z0-9][A-Za-z0-9._/-]*$}, name) and not String.contains?(name, "..")

  defp maybe_clean(_dir, false, _opts), do: {:ok, ""}
  defp maybe_clean(dir, true, opts), do: git(dir, ["clean", "--quiet", "-fd"], opts)

  # The worker's own copy of `Forge.Git.identity/0`: it cannot depend on platform code
  # (`CLAUDE.md` § Layout), so the two are kept equal by hand.

  # The harness runs with a private HOME, so a fresh clone has no global identity and the agent's
  # first commit would fail with git's "please tell me who you are".
  defp identity(dir, opts) do
    {name, email} = Keyword.get(opts, :identity, {"forge", "forge@localhost"})

    with {:ok, _out} <- git(dir, ["config", "--local", "user.name", name], opts),
         {:ok, _out} <- git(dir, ["config", "--local", "user.email", email], opts) do
      :ok
    end
  end

  # **What the agent's own git needs, written into the checkout**: the filters and the `pre-push`
  # hook (`git lfs install --local`), so an agent that commits an LFS file and pushes uploads it; the
  # same pins as every call here carries, so a `.lfsconfig` it commits cannot move the endpoint; and
  # the credential helper, which answers the platform's host and no other. Run on every clone and
  # every refresh — a template or a seed from before is put right on its next use — and as `as`: the
  # worker's own into an empty directory, the job's user's afterwards.
  defp configure(dir, opts) do
    url = Keyword.get(opts, :url)

    settings =
      [
        {"lfs.skipdownloaderrors", "false"},
        {"lfs.locksverify", "false"}
      ] ++ pins(url) ++ host_settings()

    with {:ok, _out} <- git(dir, ["lfs", "install", "--local", "--force"], opts),
         :ok <- config_all(dir, settings, opts),
         :ok <- put_values(dir, "lfs.fetchinclude", [""], opts),
         :ok <- put_values(dir, "lfs.fetchexclude", [""], opts) do
      credential_helper(dir, url, opts)
    end
  end

  # The checkout's own config, on Windows, for the agent's own git: its commits are not converted
  # either. (`core.longpaths` and `core.quotepath` are per call, above, and the agent's own git runs
  # with the user's.)
  defp host_settings do
    if ForgeWorker.Host.windows?(), do: [{"core.autocrlf", "false"}], else: []
  end

  defp config_all(dir, settings, opts) do
    Enum.reduce_while(settings, :ok, fn {key, value}, :ok ->
      case git(dir, ["config", "--local", key, value], opts) do
        {:ok, _out} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # An empty entry first, which resets the list, so nothing configured earlier answers for it.
  defp credential_helper(dir, url, opts) do
    case helper(url) do
      nil -> :ok
      helper -> put_values(dir, "credential.helper", ["", helper], opts)
    end
  end

  # **Makes `key` in the checkout's own config hold `values`, in that order, the first of them
  # empty.** An empty value is what resets a list (`credential.helper`) and what overrides a
  # `.lfsconfig` (`lfs.fetchinclude`), and `git config key ""` cannot write one on Windows, where
  # the empty argument is dropped (`Host.no_empty_args!/2`). So git is asked with arguments that
  # are never empty: whether the entries are already as wanted (they are, on every refresh after
  # the first, and then nothing is written), the old ones removed, the empty one written as a line
  # of text, and the rest added by git, which does the quoting of a value that is a script.
  defp put_values(dir, key, ["" | rest] = values, opts) do
    expected = Enum.map_join(values, &(&1 <> "\n"))

    case git(dir, ["config", "--local", "--get-all", key], opts) do
      {:ok, ^expected} ->
        :ok

      _other ->
        with :ok <- unset_all(dir, key, opts),
             :ok <- append_empty(dir, key, opts) do
          add_all(dir, key, rest, opts)
        end
    end
  end

  # Status 5 is "there is no such key", which is what this is for.
  defp unset_all(dir, key, opts) do
    case git(dir, ["config", "--local", "--unset-all", key], opts) do
      {:ok, _out} -> :ok
      {:error, {5, _out}} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp add_all(dir, key, values, opts) do
    Enum.reduce_while(values, :ok, fn value, :ok ->
      case git(dir, ["config", "--local", "--add", key, value], opts) do
        {:ok, _out} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # `[section]` and `name =` at the end of `.git/config`. **Where it is written is the model of who
  # may write there**: a Windows job is the worker's own user, so the worker writes the file; on
  # Linux the tree is the job's (`as` is `setpriv` into its user, and a worker running as root that
  # opened a path in it could be made to write through a link the job had put there), so the line is
  # written by `sh` run as that user, from a script that holds no part of the key.
  defp append_empty(dir, key, opts) do
    [section, name] = String.split(key, ".", parts: 2)

    if ForgeWorker.Host.windows?() do
      text = "[#{section}]\n\t#{name} =\n"

      case File.write(Path.join([dir, ".git", "config"]), text, [:append]) do
        :ok -> :ok
        {:error, reason} -> {:error, {:config, reason}}
      end
    else
      script = ~S|printf '[%s]\n\t%s =\n' "$1" "$2" >> .git/config|

      with {:ok, _out} <- run(dir, "sh", ["-c", script, "sh", section, name], opts), do: :ok
    end
  end

  @doc """
  The LFS endpoint git-lfs derives from a remote: `<url>/info/lfs` for an http(s) URL ending in
  `.git` and `<url>.git/info/lfs` for one that does not, and `file://<path>` for a local path, which
  git-lfs serves from the repository's own `lfs/objects` with no HTTP. `nil` for anything else.
  """
  @spec endpoint(String.t() | nil) :: String.t() | nil
  def endpoint("http" <> _rest = url) do
    if Regex.match?(@hostport, url) do
      trimmed = String.trim_trailing(url, "/")

      if String.ends_with?(trimmed, ".git"),
        do: trimmed <> "/info/lfs",
        else: trimmed <> ".git/info/lfs"
    end
  end

  def endpoint("/" <> _rest = path), do: "file://" <> path
  def endpoint(_other), do: nil

  defp pins(url) do
    case endpoint(url) do
      nil -> []
      endpoint -> [{"lfs.url", endpoint}, {"lfs.pushurl", endpoint}]
    end
  end

  @doc """
  A credential helper that prints `$FORGE_GIT_TOKEN` for `get` and for the platform's own protocol
  and host (and port) only, or `nil` when `url` names none a shell may be given. Any other request —
  another host, another protocol, `store`, `erase` — is answered with nothing, so git has no
  credential to send there. The host is matched against a name, an address or a bracketed IPv6 literal, and a port, before it is written
  into the script, so what is in the script is a name and nothing else.
  """
  @spec helper(String.t() | nil) :: String.t() | nil
  def helper(url) when is_binary(url) do
    case Regex.run(@hostport, url) do
      [_all, protocol, host] ->
        ~s/!f() { [ "$1" = get ] || exit 0; p=; h=; / <>
          ~s/while IFS== read -r k v; do case $k in protocol) p=$v;; host) h=$v;; esac; done; / <>
          ~s/[ "$p" = #{protocol} ] && [ "$h" = "#{host}" ] || exit 0; / <>
          ~S|printf 'username=forge\npassword=%s\n' "$FORGE_GIT_TOKEN"; }; f|

      _none ->
        nil
    end
  end

  def helper(_url), do: nil

  # `as` is required rather than defaulted: a call that forgot it would be git run as root in a
  # job's tree, which is the one thing this module is careful never to do.
  defp git(dir, args, opts), do: run(dir, "git", prefix(Keyword.get(opts, :url)) ++ args, opts)

  defp run(dir, program, args, opts) do
    as = Keyword.fetch!(opts, :as)

    {executable, args} = as.(program, args)
    ForgeWorker.Host.no_empty_args!(executable, args)

    env =
      [
        {"GIT_TERMINAL_PROMPT", "0"},
        # Nothing the worker was started with may tell git-lfs to leave pointers where files go.
        {"GIT_LFS_SKIP_SMUDGE", nil},
        # **An equivalent mutant**: with it set in the worker's environment `git lfs push` run by
        # hand uploads all the same (watched), and the `pre-push` hook it does skip is not what
        # uploads here (`push/1` runs `git lfs push` first), so nothing a test can see changes.
        {"GIT_LFS_SKIP_PUSH", nil}
      ] ++
        case Keyword.get(opts, :token) do
          nil -> []
          token when is_function(token, 0) -> [{"FORGE_GIT_TOKEN", token.()}]
          token when is_binary(token) -> [{"FORGE_GIT_TOKEN", token}]
        end

    case System.cmd(executable, args,
           cd: dir,
           stderr_to_stdout: true,
           env: ForgeWorker.Config.with_spawn_env(env)
         ) do
      {out, 0} -> {:ok, out}
      {out, code} -> {:error, {code, redact(out)}}
    end
  end

  # The settings that go in front of every call. The helper's list is reset first, as it was.
  defp prefix(url) do
    helper =
      case helper(url) do
        nil -> []
        helper -> ["-c", "credential.helper=" <> helper]
      end

    pins = Enum.flat_map(pins(url), fn {key, value} -> ["-c", key <> "=" <> value] end)

    ["-c", "credential.helper="] ++ helper ++ @lfs ++ pins ++ host_pins()
  end

  @doc """
  What git is told on every call **on Windows**, and nothing elsewhere: `core.autocrlf=false` (Git
  for Windows' installer sets it to `true` for the user, and a checkout that converted line endings
  would hand a job files that are not the ones committed, and commit its own back converted),
  `core.longpaths=true` (a legacy project's paths pass 260 characters) and `core.quotepath=false`
  (a name with an umlaut is listed as it is spelt, not as an escaped octal string in quotes).
  Given as `-c`, so a user's global config and
  a checkout's own cannot undo them (`docs/design/worker-windows.md` § The profile, and what a job is given).
  """
  @spec host_pins() :: [String.t()]
  def host_pins do
    if ForgeWorker.Host.windows?() do
      Enum.flat_map(@windows_pins, fn {key, value} -> ["-c", key <> "=" <> value] end)
    else
      []
    end
  end

  # git echoes the remote URL in its errors, and a caller may have put the token in one. The
  # error becomes the job's failure reason, crosses the channel and is written to the platform's
  # event log, so a credential that reaches here is recorded permanently.
  #
  # Defence in depth, and deliberately untested: git 2.55 already strips the userinfo from the
  # URL it prints, and no failure that could be produced — refused connection, unresolvable host,
  # rejected port, unknown protocol, over http and ssh — puts the credential in the output at
  # all. A mutation sweep flagged this line as unprotected; it is an equivalent mutant against
  # this git, not a missing test, and writing one would mean asserting a string git never emits.
  # Kept because older git did echo credentials and the cost of being wrong here is a token in a
  # log for ever.
  defp worker(executable, args), do: {executable, args}

  defp redact(out), do: String.replace(out, ~r{//[^/@\s]+@}, "//")
end
