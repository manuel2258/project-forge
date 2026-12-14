defmodule Forge.Storage do
  @moduledoc """
  Bytes the database does not hold: artifact blobs and worker seeds. One behaviour, one
  implementation (a directory on this host, `Forge.Storage.Local`). A second, S3-compatible one
  would go behind the same callbacks; it is not scheduled, and `docs/design/storage.md`
  § What would move this to S3 says what would change that. The behaviour is what keeps the
  option cheap rather than what promises to use it.

  Both a byte form and a path form exist deliberately: a transcript is small and wants
  `get/1`, a seed is hundreds of megabytes and must never pass through a binary. There is
  no callback that returns a path — that is what would make the S3 implementation
  impossible, and what would quietly reintroduce the assumption that the platform and the
  worker share a disk.
  """

  alias Forge.Storage.Key

  @type key :: String.t()
  @type info :: %{size: non_neg_integer(), hash: String.t()}
  @type source :: {:file, Path.t()} | iodata()

  @doc "Writes `source` at `key`. Fails with `:exists` rather than overwriting a blob."
  @callback put(key(), source(), keyword()) :: {:ok, info()} | {:error, :exists | term()}
  @callback get(key()) :: {:ok, binary()} | {:error, :not_found | term()}
  @doc "Writes the object at `key` to `path`, without holding it in memory."
  @callback fetch(key(), Path.t()) :: {:ok, info()} | {:error, :not_found | term()}
  @callback stat(key()) :: {:ok, info()} | {:error, :not_found}
  @doc """
  The object's size and `length` bytes of it from `offset`, fewer at its end — without reading or
  hashing the rest, which `stat/1` does. What a log's two ends are read with, on a page that asks
  on every load (`Forge.Artifacts.excerpt/3`); an S3 implementation would be a ranged GET.
  """
  @callback read_range(key(), non_neg_integer(), non_neg_integer()) ::
              {:ok, %{size: non_neg_integer(), bytes: binary()}} | {:error, :not_found | term()}
  @callback delete(key()) :: :ok | {:error, term()}
  @doc """
  Every object whose key starts with `prefix` and its size, in no order and never an implementation's
  own temporary file. A prefix is whole segments and then `/`, or whole segments and the start of
  the last one (`Forge.Storage.Key.validate_prefix/1`); an S3 store lists by prefix the same way.
  Not a path and not a walk of the host's disk: what the archive finds a job's older sessions with.
  """
  @callback list(prefix :: String.t()) ::
              {:ok, [%{key: key(), size: non_neg_integer()}]} | {:error, term()}

  @uri_scheme "store:"

  @spec put(key(), source(), keyword()) :: {:ok, info()} | {:error, term()}
  def put(key, source, opts \\ []) do
    with {:ok, key} <- Key.validate(key), do: impl().put(key, source, opts)
  end

  # **The store decides what a missing object means** (`docs/design/storage.md` § Serving): a
  # `:not_found` from a read is asked of the archive (`Forge.Archiving.gone/1`, one indexed lookup,
  # only on a miss — a hit pays for nothing), and becomes `{:packed, at}` for a key whose bytes
  # the archive holds in a pack and `{:removed, at}` for one it deleted, so no door answers a
  # packed file with a 404 or a 500.
  @type gone :: {:packed, DateTime.t()} | {:removed, DateTime.t()}

  @spec get(key()) :: {:ok, binary()} | {:error, :not_found | gone() | term()}
  def get(key) do
    with {:ok, key} <- Key.validate(key), do: key |> impl().get() |> explain(key)
  end

  @spec fetch(key(), Path.t()) :: {:ok, info()} | {:error, :not_found | gone() | term()}
  def fetch(key, path) do
    with {:ok, key} <- Key.validate(key), do: key |> impl().fetch(path) |> explain(key)
  end

  @spec stat(key()) :: {:ok, info()} | {:error, :not_found | gone() | term()}
  def stat(key) do
    with {:ok, key} <- Key.validate(key), do: key |> impl().stat() |> explain(key)
  end

  @spec read_range(key(), non_neg_integer(), non_neg_integer()) ::
          {:ok, %{size: non_neg_integer(), bytes: binary()}}
          | {:error, :not_found | gone() | term()}
  def read_range(key, offset, length) do
    with {:ok, key} <- Key.validate(key),
         do: key |> impl().read_range(offset, length) |> explain(key)
  end

  defp explain({:error, :not_found}, key) do
    case Forge.Archiving.gone(key) do
      nil -> {:error, :not_found}
      gone -> {:error, gone}
    end
  end

  defp explain(result, _key), do: result

  @doc """
  The objects under `prefix`, with their sizes (`c:list/1`). The prefix is validated first, as a key
  is, so a traversal is not a listing of somewhere else.
  """
  @spec list(String.t()) :: {:ok, [%{key: key(), size: non_neg_integer()}]} | {:error, term()}
  def list(prefix) do
    with {:ok, prefix} <- Key.validate_prefix(prefix), do: impl().list(prefix)
  end

  @spec delete(key()) :: :ok | {:error, term()}
  def delete(key) do
    with {:ok, key} <- Key.validate(key), do: impl().delete(key)
  end

  @doc """
  The `blob_uri` form of a key. Milestone 1 rows carry `file://` instead and are read, never
  written: `artifact_version` is append-only, so rewriting them would mean dropping the
  trigger that says so.
  """
  @spec uri(key()) :: String.t()
  def uri(key), do: @uri_scheme <> key

  @doc "The key in a `store:` URI, or `:error` for any other scheme."
  @spec key_from_uri(String.t()) :: {:ok, key()} | :error
  def key_from_uri(@uri_scheme <> key) do
    case Key.validate(key) do
      {:ok, key} -> {:ok, key}
      {:error, _reason} -> :error
    end
  end

  def key_from_uri(_uri), do: :error

  @doc "The hash form the artifact store records: `sha256:<lowercase hex>`."
  @spec hash(iodata()) :: String.t()
  def hash(content), do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, content), case: :lower)

  defp impl, do: config(:impl, Forge.Storage.Local)

  @doc false
  def config(key, default),
    do: Forge.Config.get_env(__MODULE__, []) |> Keyword.get(key, default)
end
