defmodule Forge.WorkerWindows do
  @moduledoc """
  What this platform knows of the Windows build of the worker its release carries
  (`docs/design/worker-windows.md` § Installing).

  **The file is the platform's own.** The release's zip is copied into the platform's static
  `assets/` folder when it is built, so it is served by the platform to anyone who can load a page
  of it, and its checksum is read from the release's `release.env` at build time (`config.exs`) and
  never from the file as served. Nothing here is a route, a token or a permission: it is one more
  public file under a public prefix (`docs/design/worker-windows.md` § What a job here can reach
  says what the build holds, which is no secret).

  Every value is validated to the shape it should have before a page draws it, since each ends up
  in a link or a sentence: a malformed release is no release, and the page then says the platform
  carries no Windows build.
  """

  @type release :: %{
          version: String.t(),
          build: String.t(),
          sha256: String.t(),
          size: pos_integer(),
          file: String.t()
        }

  @doc "The Windows build this platform was built with, or nil: a development node, or a malformed release."
  @spec release() :: release() | nil
  def release do
    case Forge.Config.get_env(__MODULE__, []) |> Keyword.get(:release) do
      %{} = raw -> validated(raw)
      _none -> nil
    end
  end

  defp validated(raw) do
    with build when is_binary(build) <- raw["build"],
         true <- build =~ ~r/\A[a-z0-9]{12}\z/,
         version when is_binary(version) <- raw["version"],
         {:ok, _} <- Version.parse(version),
         sha when is_binary(sha) <- raw["sha256"],
         true <- sha =~ ~r/\A[0-9a-f]{64}\z/,
         {size, ""} when size > 0 <- size(raw["size"]),
         file when is_binary(file) <- raw["file"],
         true <- file =~ ~r/\Aforge-worker-windows-[0-9A-Za-z.+-]+\.zip\z/ do
      %{version: version, build: build, sha256: sha, size: size, file: file}
    else
      _invalid -> nil
    end
  end

  defp size(value) when is_integer(value), do: {value, ""}
  defp size(value) when is_binary(value), do: Integer.parse(value)
  defp size(_value), do: :error

  @doc """
  Where the build is downloaded from: a path on this platform, `/assets/<file>`, or nil when it
  carries none. A path and not an address: the page links to its own origin.
  """
  @spec download_path() :: String.t() | nil
  def download_path do
    case release() do
      nil -> nil
      %{file: file} -> "/assets/" <> file
    end
  end

  @doc "The checksum as a line shows it: the first six hexadecimal digits, an ellipsis, the last four."
  @spec short_sha(String.t()) :: String.t()
  def short_sha(sha) when byte_size(sha) == 64,
    do: binary_part(sha, 0, 6) <> "…" <> binary_part(sha, 60, 4)
end
