defmodule ForgeWorker.CheckoutFixtures do
  @moduledoc """
  A remote repository to check out from, made and changed the same way whichever checkout is in
  force (`ForgeWorker.Checkout.impl/0`): a bare repository on disk for `Checkout.Git`, an entry of the
  store for `Checkout.Memory`. The contract (`ForgeWorker.CheckoutContract`) uses nothing else to
  build what it checks out of or to read what a push left, so these are held to it as well.

  A remote has its branches (`main` and `ticket/1` unless said) from one commit, which holds `files`.
  **Commit ids are never compared across implementations**, only an id with another of the same
  repository.
  """

  alias ForgeWorker.Checkout.Memory

  @author [
    {"GIT_AUTHOR_NAME", "t"},
    {"GIT_AUTHOR_EMAIL", "t@forge"},
    {"GIT_COMMITTER_NAME", "t"},
    {"GIT_COMMITTER_EMAIL", "t@forge"}
  ]

  @doc "A remote holding `files` (`%{path => content}`) on each of `branches`; its URL."
  @spec remote(%{String.t() => String.t()}, [String.t()]) :: String.t()
  def remote(files, branches \\ ["main", "ticket/1"]) do
    case ForgeWorker.Checkout.impl() do
      Memory ->
        Memory.new_remote(files, branches)

      _git ->
        bare =
          Path.join(ForgeTest.Case.tmp_dir(), "remote-#{System.unique_integer([:positive])}.git")

        git!(Path.dirname(bare), ["init", "--quiet", "--bare", "--initial-branch=main", bare])
        work = bare <> "-work"
        git!(Path.dirname(bare), ["clone", "--quiet", bare, work])
        write(work, files)
        git!(work, ["add", "-A"])
        git!(work, ["commit", "--quiet", "-m", "initial"])

        git!(work, [
          "push",
          "--quiet",
          "origin",
          "HEAD:refs/heads/main",
          "HEAD:refs/heads/ticket/1"
        ])

        bare
    end
  end

  @doc "Commits `files` (a path to nil removes it) onto `branch` of the remote; the new commit."
  @spec commit_to_remote(String.t(), String.t(), map(), String.t()) :: String.t()
  def commit_to_remote(url, branch, files, message \\ "change") do
    case ForgeWorker.Checkout.impl() do
      Memory ->
        Memory.commit_to(url, branch, files, message)

      _git ->
        work = Path.join(ForgeTest.Case.tmp_dir(), "work-#{System.unique_integer([:positive])}")
        git!(Path.dirname(work), ["clone", "--quiet", "--branch", branch, url, work])
        write(work, files)
        git!(work, ["add", "-A"])
        git!(work, ["commit", "--quiet", "-m", message])
        git!(work, ["push", "--quiet", "origin", "HEAD:refs/heads/" <> branch])
        String.trim(git!(work, ["rev-parse", "HEAD"]))
    end
  end

  @doc "A new branch `name` of the remote, at the head of the branch `from`."
  @spec branch(String.t(), String.t(), String.t()) :: :ok
  def branch(url, name, from) do
    case ForgeWorker.Checkout.impl() do
      Memory -> Memory.branch(url, name, from)
      _git -> git!(Path.dirname(url), ["--git-dir", url, "branch", name, from]) && :ok
    end
  end

  @doc "What the remote holds at the ref (`refs/heads/x`, `refs/forge/kept/j`), or nil."
  @spec remote_ref(String.t(), String.t()) :: String.t() | nil
  def remote_ref(url, ref) do
    case ForgeWorker.Checkout.impl() do
      Memory ->
        Memory.remote_ref(url, ref)

      _git ->
        case System.cmd("git", ["--git-dir", url, "rev-parse", "--verify", "--quiet", ref]) do
          {out, 0} -> String.trim(out)
          _ -> nil
        end
    end
  end

  @doc "The remote's branch head, or nil."
  @spec remote_head(String.t(), String.t()) :: String.t() | nil
  def remote_head(url, branch), do: remote_ref(url, "refs/heads/" <> branch)

  @doc "The content of `path` at the remote's `branch`, or nil."
  @spec remote_file(String.t(), String.t(), String.t()) :: binary() | nil
  def remote_file(url, branch, path) do
    case ForgeWorker.Checkout.impl() do
      Memory ->
        Memory.remote_file(url, branch, path)

      _git ->
        case System.cmd("git", ["--git-dir", url, "show", "refs/heads/#{branch}:#{path}"],
               stderr_to_stdout: true
             ) do
          {out, 0} -> out
          _ -> nil
        end
    end
  end

  @doc "What an agent that ran `git push` itself does: the remote's branch is the checkout's HEAD."
  @spec agent_push(String.t(), String.t()) :: :ok
  def agent_push(dir, branch) do
    case ForgeWorker.Checkout.impl() do
      Memory -> Memory.push_head(dir, branch)
      _git -> git!(dir, ["push", "--quiet", "origin", "HEAD:refs/heads/" <> branch]) && :ok
    end
  end

  defp write(dir, files) do
    for {path, content} <- files do
      full = Path.join(dir, path)

      if is_nil(content) do
        File.rm!(full)
      else
        File.mkdir_p!(Path.dirname(full))
        File.write!(full, content)
      end
    end
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, env: @author, stderr_to_stdout: true)
    out
  end
end
