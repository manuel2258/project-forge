defmodule ForgeWorker.Checkout do
  @moduledoc """
  The working copy a job runs in, behind a seam (`docs/design/testing.md` § Seams): this module is
  the facade every caller uses, and the implementation in force answers.

    * `ForgeWorker.Checkout.Git` is the real one: git over smart HTTP with the job's own token, its
      Git LFS filters, `--force-with-lease` and the rest. **All of what the checkout promises is
      documented there**, function by function.
    * `ForgeWorker.Checkout.Memory` (test support) keeps remote repositories in a store the test owns
      and a worktree as plain files, and raises `Unsupported` for what it cannot be faithful to
      (LFS, a merge the squash would keep, a `.gitignore` beyond plain names).

  `ForgeWorker.CheckoutContract` is run against both. The one in force is
  `ForgeWorker.Config.seam/2`'s `:checkout`: in a release always `Checkout.Git`, with nothing read.

  `endpoint/1` and `helper/1` are pure and are git's, whichever is in force.
  """

  @type opts :: ForgeWorker.Checkout.Git.opts()

  @callback ensure(opts()) :: :ok | {:error, term()}
  @callback remote(String.t(), String.t(), ForgeWorker.Slice.as()) :: :ok | {:error, term()}
  @callback squash(String.t(), String.t(), String.t(), ForgeWorker.Slice.as(), keyword()) ::
              {:ok, boolean()} | {:error, term()}
  @callback lease(String.t(), String.t(), ForgeWorker.Slice.as()) ::
              {:ok, String.t()} | {:error, term()}
  @callback adopt(opts()) :: {:ok, String.t()} | {:error, term()}
  @callback push(opts()) :: :ok | {:moved, %{String.t() => String.t() | nil}} | {:error, term()}
  @callback detach(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  @callback ignored(String.t(), ForgeWorker.Slice.as()) ::
              {:ok, [{String.t(), :dir | :file}]} | {:error, term()}
  @callback head(String.t(), ForgeWorker.Slice.as()) :: {:ok, String.t()} | {:error, term()}
  @callback rev(String.t(), String.t(), ForgeWorker.Slice.as()) ::
              {:ok, String.t()} | {:error, term()}

  @doc "The implementation in force: git, unless a test says otherwise."
  @spec impl() :: module()
  def impl, do: ForgeWorker.Config.seam(:checkout, ForgeWorker.Checkout.Git)

  @doc "See `ForgeWorker.Checkout.Git.ensure/1`."
  def ensure(opts), do: impl().ensure(opts)

  @doc "See `ForgeWorker.Checkout.Git.remote/3`."
  def remote(dir, url, as), do: impl().remote(dir, url, as)

  @doc "See `ForgeWorker.Checkout.Git.squash/5`."
  def squash(dir, base, message, as, opts \\ []), do: impl().squash(dir, base, message, as, opts)

  @doc "See `ForgeWorker.Checkout.Git.lease/3`."
  def lease(dir, branch, as), do: impl().lease(dir, branch, as)

  @doc "See `ForgeWorker.Checkout.Git.adopt/1`."
  def adopt(opts), do: impl().adopt(opts)

  @doc "See `ForgeWorker.Checkout.Git.push/1`."
  def push(opts), do: impl().push(opts)

  @doc "See `ForgeWorker.Checkout.Git.detach/3`."
  def detach(dir, sha, opts), do: impl().detach(dir, sha, opts)

  @doc "See `ForgeWorker.Checkout.Git.ignored/2`."
  def ignored(dir, as), do: impl().ignored(dir, as)

  @doc "See `ForgeWorker.Checkout.Git.head/2`."
  def head(dir, as), do: impl().head(dir, as)

  @doc "See `ForgeWorker.Checkout.Git.rev/3`."
  def rev(dir, ref, as), do: impl().rev(dir, ref, as)

  @doc "See `ForgeWorker.Checkout.Git.endpoint/1`."
  defdelegate endpoint(url), to: ForgeWorker.Checkout.Git

  @doc "See `ForgeWorker.Checkout.Git.helper/1`."
  defdelegate helper(url), to: ForgeWorker.Checkout.Git
end
