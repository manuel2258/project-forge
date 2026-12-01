defmodule Forge.TempFile do
  @moduledoc """
  The platform's temporary files: what a request streams a body into, and what a large blob is
  downloaded to before it is sent.

  **A root of its own**, `Forge.Config.get_env(:tmp_root)` or the system's temporary directory, so
  that a test points it at its own directory and two of them never share one
  (`docs/design/testing.md` § No global state). `Plug.Upload.random_file/1` could not be pointed
  anywhere: it is one server's directory for the node.

  `random_file/1` is the same promise as Plug's: a new empty file, removed when the process that
  asked for it dies unless `delete/1` removed it first.
  """

  @doc "The directory every file here lives under."
  @spec dir() :: Path.t()
  def dir, do: Path.join(Forge.Config.get_env(:tmp_root) || System.tmp_dir!(), "forge-tmp")

  @doc "A new, empty file named for `prefix`, removed when the calling process dies."
  @spec random_file(String.t()) :: {:ok, Path.t()} | {:error, File.posix()}
  def random_file(prefix) do
    dir = dir()
    name = prefix <> "-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    path = Path.join(dir, name)

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(path, "", [:exclusive]) do
      GenServer.cast(Forge.TempFile.Reaper, {:track, self(), path})
      {:ok, path}
    end
  end

  @doc "Removes `path`, a file `random_file/1` made, now."
  @spec delete(Path.t()) :: :ok
  def delete(path) do
    File.rm(path)
    GenServer.cast(Forge.TempFile.Reaper, {:forget, path})
  end
end
