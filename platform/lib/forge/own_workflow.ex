defmodule Forge.OwnWorkflow do
  @moduledoc """
  What a ticket whose switch is on does with a change to its workflow on its own branch
  (`docs/design/own-workflow.md`, ticket 108): reads it once, at one commit, and says whether it can
  be pinned, with what, or why not.

  **Git reads only, and never under a row lock.** `prepare/2` is called before the transaction that
  applies a change (`Forge.Engine`), which locks the ticket, checks that the switch and the pin are
  what `prepare/2` saw, and then writes the pin through `Forge.Engine.put_repin/4`. What is pinned is
  what was read: the prepared map and the commit travel together, and every prompt and script is read
  from that commit and never from the branch by name a second time (`pin/2` keeps it reachable).

  `prepare/2` answers:

    * `:none` — there is nothing to apply: nothing under `.forge/` that is this ticket's differs
      between the pin and the head read.
    * `{:apply, prepared}` — `Forge.Tickets.prepare_repin/3`'s map, with `source` (`:default` or
      `:branch`), `head`, `against` (the pin the change was prepared against) and `baseline_secrets`.
    * `{:refuse, refusal}` — the change cannot be applied: `%{commit, code, why, secret}`. `code` is
      `type_gone`, `invalid`, `unreadable`, `no_state` or `secret`.
  """

  alias Forge.{Git, Projects, Tickets}
  alias Forge.Tickets.Ticket
  alias ForgeCore.Workflow

  @why_limit 4_000

  @type refusal :: %{
          required(:commit) => String.t(),
          required(:code) => String.t(),
          required(:why) => String.t(),
          required(:secret) => String.t() | nil,
          optional(:against) => String.t()
        }

  @typedoc "`Forge.Tickets.prepare_repin/3`'s map, and where it was read from."
  @type prepared :: map()

  @typedoc "What a change comes to: applied, or refused. Each carries the pin it was prepared against."
  @type result :: {:apply, prepared()} | {:refuse, refusal()}

  @doc """
  What the ticket's own branch changed in its workflow, read at `at:` (default the head of
  `ticket/<n>`).

  A branch that holds the default branch's own workflow is read as the default's even when nothing
  differs from the pin, while the ticket is pinned from its branch: that is how a person's Re-pin
  ends the merge guard (`docs/design/own-workflow.md` § The merge guard). Otherwise a pin that is
  already right is `:none`.
  """
  @spec prepare(Ticket.t(), keyword()) :: :none | result()
  def prepare(%Ticket{} = ticket, opts \\ []) do
    case read_change(ticket, opts) do
      {:refuse, refusal} -> {:refuse, Map.put(refusal, :against, ticket.workflow_commit)}
      other -> other
    end
  end

  defp read_change(%Ticket{} = ticket, opts) do
    project = Projects.get!(ticket.project_id)
    repo = Projects.repo_path(project)

    with {:ok, head} <- head(repo, ticket, opts[:at]),
         {:ok, all} <- forge_paths(repo, ticket.workflow_commit, head) do
      changed = Tickets.relevant_paths(all, ticket.ticket_type)
      identical = identical_to_default(repo, project, ticket, head)
      others? = others_changed?(repo, project, head, ticket)

      cond do
        # The branch holds the default branch's own workflow: what an update step's merge, or a job's
        # own merge of the default branch, leaves. Read at the default branch's head, as admission
        # does, so the ticket is not made to wait for approval over a change it never made. Not so
        # while it also changes another type's file, which no pin of this type reads but which merges
        # with the ticket all the same.
        match?({:ok, _default}, identical) and not others? and
            (changed != [] or ticket.workflow_from == :branch) ->
          {:ok, default} = identical
          read(project, ticket, default, :default)

        changed == [] and (not others? or ticket.workflow_from == :branch) ->
          :none

        # Nothing of this type's own changed but another type's file did: pinned from the branch at
        # its head all the same, to what the pin already holds, so that the merge guard follows
        # (`docs/design/own-workflow.md` § The merge guard).
        true ->
          read(project, ticket, head, :branch)
      end
    else
      # A branch that is gone, or a diff git cannot make, has nothing this reads: the ticket's pin
      # stands, and the next job's end asks again.
      {:error, _unreadable} -> :none
    end
  end

  # `H`: the head of the ticket's branch, or the commit the caller names.
  defp head(repo, %Ticket{branch: branch}, nil), do: Git.resolve(repo, "refs/heads/" <> branch)
  defp head(_repo, _ticket, sha) when is_binary(sha), do: {:ok, sha}

  defp changed(repo, pinned, head, %Ticket{ticket_type: type}) do
    with {:ok, paths} <- forge_paths(repo, pinned, head),
         do: {:ok, Tickets.relevant_paths(paths, type)}
  end

  # Whether the ticket's merge would carry a change to another type's file: a path under `.forge/`
  # that is not this type's and that the merge of `H` into the default branch's head `D` leaves
  # different from `D`'s. **Measured by the merge's own model** (a merge, in memory, and a diff of its
  # tree against `D`), not by comparing two diffs of the branch: a change main made since the branch
  # left it, what an update step's merge brought in, and what a job's own merge of main left (the
  # worker squashes it into a single parent unless the run was given the default branch, so the merge
  # base stays at the fork point) are all `D`'s own and carry nothing, while the branch's change to
  # a file does, whatever main has done to the rest of it since. Both diffs read without renames:
  # a rename is listed under its destination alone, so a removal paired with an addition in one list
  # and not in the other was lost to an intersection.
  #
  # **Not from the pin**: once the ticket is pinned from its branch at `H`, the next read diffs `H`
  # against `H` and sees nothing, while the file still differs from the default branch's and still
  # merges. A git that cannot say keeps the guard up (a read that fails open would end it), and so
  # does a merge that conflicts while the guard is already up (the ticket is pinned from its branch)
  # or another type's file differs from `D`'s: a conflicted merge has no tree to say what the rename
  # carries, and a read that knows less than the one that raised the guard never lowers it.
  defp others_changed?(repo, project, head, %Ticket{ticket_type: type} = ticket) do
    with {:ok, default} <- Git.resolve(repo, "refs/heads/" <> project.default_branch),
         {:ok, differing} <- forge_paths(repo, default, head) do
      up? = ticket.workflow_from == :branch or others(differing, type) != []
      merge_carries_others?(repo, default, head, type, up?)
    else
      _unknown -> true
    end
  end

  # Always the merge, never a shortcut from what differs between `D` and `H` under `.forge/`: git's
  # merge follows a rename `main` made into `.forge/` from outside it and applies the branch's edit of
  # the old path to the new one, a change to another type's file under a path nothing in that diff
  # shows. `up?` (the guard is already up, or another type's path differs between `D` and `H`) is the
  # answer only where the merge gives none: when it conflicts, the one case in which it carries
  # nothing to diff. A conflict in this type's own file or in code, on a ticket pinned from the
  # default branch with no other type's file differing, is no reason to raise the guard.
  defp merge_carries_others?(repo, default, head, type, up?) do
    case Git.merge_tree(repo, default, head) do
      {:ok, tree} -> merged_others?(repo, default, tree, type)
      {:conflict, _paths} -> up?
      {:error, _unknown} -> true
    end
  end

  defp merged_others?(repo, default, tree, type) do
    with {:ok, merged} <- Git.commit_tree(repo, tree, [default], "what the merge carries", nil),
         {:ok, carried} <- forge_paths(repo, default, merged) do
      others(carried, type) != []
    else
      _unknown -> true
    end
  end

  # Every path under `.forge/` that differs, a removal and an addition each under its own path.
  defp forge_paths(repo, from, to),
    do: Git.changed_paths(repo, from, to, [".forge"], renames: false)

  defp others(paths, type), do: paths -- Tickets.relevant_paths(paths, type)

  # `{:ok, D}` when the same filtered diff from the default branch's head to `H` is empty.
  defp identical_to_default(repo, project, ticket, head) do
    with {:ok, default} <- Git.resolve(repo, "refs/heads/" <> project.default_branch),
         {:ok, []} <- changed(repo, default, head, ticket) do
      {:ok, default}
    else
      _different_or_unknown -> :different
    end
  end

  # One read of the workflow at `sha`, by the same validation admission and a re-pin use.
  defp read(project, ticket, sha, source) do
    case Tickets.prepare_repin(project, ticket, at: sha) do
      {:ok, prepared} ->
        prepared
        |> Map.merge(%{source: source, head: sha, against: ticket.workflow_commit})
        |> judge(ticket)

      {:error, reason} ->
        {:refuse, refusal(sha, code(reason), Forge.Update.skip_words(reason), nil)}
    end
  end

  # Whether the workflow read can be pinned: it has the state the ticket is in, and — when it was
  # read from the branch — names no secret the baseline did not.
  defp judge(%{workflow: workflow, head: head} = prepared, %Ticket{state: state} = ticket) do
    outside = if prepared.source == :branch, do: outside_baseline(prepared, ticket), else: []

    cond do
      Workflow.state(workflow, state) == nil ->
        why = "the workflow has no state `#{state}`, which the ticket is in"
        {:refuse, refusal(head, "no_state", why, nil)}

      outside != [] ->
        {:refuse, refusal(head, "secret", secret_words(outside), hd(outside))}

      true ->
        {:apply, Map.put(prepared, :baseline_secrets, baseline(prepared, ticket))}
    end
  end

  # **A self-written workflow may not give the ticket a secret it did not have.** The baseline is
  # the workflow the ticket was last pinned to from the default branch: kept on the row from the
  # first pin read from the branch, and the current pin's own names until then.
  defp baseline(%{source: :default}, _ticket), do: nil

  defp baseline(%{source: :branch}, %Ticket{baseline_secrets: names}) when is_list(names),
    do: names

  defp baseline(%{source: :branch}, %Ticket{} = ticket),
    do: ticket |> Tickets.workflow() |> Workflow.secret_names()

  defp outside_baseline(%{workflow: workflow} = prepared, ticket),
    do: Workflow.secret_names(workflow) -- baseline(prepared, ticket)

  defp secret_words([name]),
    do:
      "the workflow names the secret `#{name}`, which the ticket's workflow did not name before; " <>
        "a secret is added through the default branch and a re-pin"

  defp secret_words(names),
    do:
      "the workflow names the secrets #{Enum.map_join(names, ", ", &"`#{&1}`")}, which the ticket's " <>
        "workflow did not name before; a secret is added through the default branch and a re-pin"

  defp refusal(commit, code, why, secret),
    do: %{commit: commit, code: code, why: cut(why), secret: secret}

  defp cut(text), do: String.slice(text, 0, @why_limit)

  @doc """
  The word the engine records for why a workflow could not be read: `type_gone`, `invalid` or
  `unreadable`. One list for an update step's skipped re-pin and for a refused change; a code added
  here is a file's own reason only when `Forge.Update.file_refusal?/1` says so.
  """
  @spec code(term()) :: String.t()
  def code({:ticket_type_gone, _name, _path}), do: "type_gone"
  def code([%ForgeCore.Error{} | _]), do: "invalid"
  def code(_other), do: "unreadable"

  @doc """
  Keeps the commit a branch pin was read at reachable: `refs/forge/workflow/<n>` points at it, because a
  job's squash rewrites `ticket/<n>` and every later prompt and script is read from the pinned
  commit. Called inside the transaction that stores the pin, after its row is written and under the ticket's lock; a pin read from the default branch needs
  nothing, which the default branch's own history keeps.
  """
  @spec pin(Ticket.t(), prepared()) :: :ok | {:error, term()}
  def pin(%Ticket{} = ticket, %{source: :branch, head: head}) do
    repo = ticket |> Tickets.project_of() |> Projects.repo_path()
    Git.pin(repo, "refs/forge/workflow/#{ticket.number}", head)
  end

  def pin(%Ticket{}, %{}), do: :ok

  @doc "The columns a pin writes beside the definition and the commit, from what `prepare/2` read."
  @spec columns(prepared()) :: map()
  def columns(%{source: :branch, baseline_secrets: names}),
    do: %{workflow_from: :branch, baseline_secrets: names}

  def columns(%{}), do: %{workflow_from: :default, baseline_secrets: nil}

  @doc """
  The facts a refusal sticks the ticket with, string keys: the commit it was read at, the code, why
  and the secret named, the commit the ticket stays on and — from a job's end — the job and the
  outcome whose edge it deferred.
  """
  @spec stop_facts(refusal(), Ticket.t(), map()) :: map()
  def stop_facts(refusal, %Ticket{} = ticket, extra \\ %{}) do
    Map.merge(
      %{
        "commit" => refusal.commit,
        "code" => refusal.code,
        "why" => refusal.why,
        "secret" => refusal.secret,
        "stays_on" => ticket.workflow_commit
      },
      extra
    )
  end

  @doc "A refusal in one line, for a ticket's stuck reason."
  @spec reason(refusal()) :: String.t()
  def reason(%{why: why}),
    do: "its workflow change was not applied: " <> String.slice(why, 0, 200)
end
