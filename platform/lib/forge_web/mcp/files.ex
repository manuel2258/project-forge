defmodule ForgeWeb.Mcp.Files do
  @moduledoc """
  A stored version read **by kind** (`read_document`, `docs/design/api-and-ui.md` § MCP): what an
  agent can use of a file without a folder to open.

  - **An image** (PNG, JPEG, GIF or WebP, at most #{div(5 * 1024 * 1024, 1024 * 1024)} MiB) comes back as an MCP `image` block the
    agent can see.
  - **Text** (valid UTF-8, no NUL, at most 1 MiB) comes back as `content`, cut at 256 KiB with
    `truncated: true` and the address of the rest.
  - **Anything else** comes back as an address: `url`, and `api_path`, relative to `$FORGE_API_URL`,
    which a machine on the internal network joins to its own `platform_url`. It is the raw download
    of the version (`GET …/artifacts/:name/:version/raw`), which the job's own token opens.

  A document (text in the database) and a commit are not files and are the API's own shape. **No
  answer holds a secret**: an address is a path and a public URL, never a token.
  """

  alias Forge.{Artifacts, Storage}
  alias Forge.Artifacts.Version
  alias ForgeWeb.Api.Render

  @image_max 5 * 1024 * 1024
  @text_max 1024 * 1024
  @inline_max 256 * 1024
  @images %{
    ".png" => "image/png",
    ".jpg" => "image/jpeg",
    ".jpeg" => "image/jpeg",
    ".gif" => "image/gif",
    ".webp" => "image/webp"
  }

  @typedoc "The answer's data, and the content blocks that go beside its text."
  @type read :: {:ok, map(), [map()]} | {:error, :not_found | ForgeWeb.Archived.gone()}

  @doc """
  `version` of `name` on ticket `number` of `project`, read by kind. A version with text in the
  database, a commit, and a file whose bytes are gone (a withdrawn attachment) are as they have
  always been: the first is the API's shape, the second the commit, the last `:not_found`. **A file
  the archive took is not a missing one**: it is `{:error, {:packed | :removed, at}}`, which the
  tool answers as 409 or 410 in words that name `unpack_ticket` (`ForgeWeb.Archived`).
  """
  @spec read(Version.t(), String.t(), pos_integer(), String.t()) :: read()
  def read(%Version{blob_uri: "store:" <> _rest = uri} = version, name, number, project) do
    with {:ok, key} <- Storage.key_from_uri(uri) |> found(),
         {:ok, %{size: size}} <- Storage.read_range(key, 0, 0) |> found() do
      data = Render.version(version, name) |> Map.put(:size, size)
      by_kind(data, version, name, size, address(project, number, name, version.version))
    end
  end

  def read(%Version{} = version, name, _number, _project),
    do: {:ok, Render.version(version, name), []}

  defp found({:ok, _} = ok), do: ok

  defp found({:error, {state, %DateTime{}}} = archived) when state in [:packed, :removed],
    do: archived

  defp found(_gone), do: {:error, :not_found}

  defp by_kind(data, version, name, size, address) do
    cond do
      image = image_type(name, size) -> image(data, version, image, address)
      size <= @text_max -> text_or_file(data, version, size, address)
      true -> {:ok, file(data, address), []}
    end
  end

  defp image_type(name, size) do
    type = Map.get(@images, name |> Path.extname() |> String.downcase())
    if type && size <= @image_max, do: type
  end

  defp image(data, version, type, address) do
    case Artifacts.content(version) do
      {:ok, bytes} ->
        block = %{"type" => "image", "data" => Base.encode64(bytes), "mimeType" => type}
        {:ok, data |> Map.merge(%{kind: "image", mime_type: type}) |> Map.merge(address), [block]}

      {:error, _gone} = error ->
        found(error)
    end
  end

  defp text_or_file(data, version, _size, address) do
    case Artifacts.content(version) do
      {:ok, bytes} ->
        if String.valid?(bytes) and not String.contains?(bytes, <<0>>),
          do: {:ok, text(data, bytes, address), []},
          else: {:ok, file(data, address), []}

      {:error, _gone} = error ->
        found(error)
    end
  end

  defp text(data, bytes, address) do
    if byte_size(bytes) > @inline_max do
      data
      |> Map.merge(%{kind: "text", content: cut(bytes), truncated: true})
      |> Map.merge(address)
    else
      Map.merge(data, %{kind: "text", content: bytes, truncated: false})
    end
  end

  # At most `@inline_max` bytes, ending on a whole character.
  defp cut(bytes) do
    head = binary_part(bytes, 0, @inline_max)
    trim_partial(head)
  end

  defp trim_partial(head) do
    if String.valid?(head),
      do: head,
      else: trim_partial(binary_part(head, 0, byte_size(head) - 1))
  end

  defp file(data, address), do: data |> Map.put(:kind, "file") |> Map.merge(address)

  # The address twice: the whole URL as `download_build` builds it, and the path under the API root,
  # for a machine that dials the platform by its internal address.
  defp address(project, number, name, version) do
    path =
      "/tickets/#{URI.encode_www_form(project)}/#{number}/artifacts/#{URI.encode_www_form(name)}/#{version}/raw"

    %{
      url: ForgeWeb.Endpoint.url() <> "/api/v1" <> path,
      api_path: path,
      note:
        "Fetch with your own token as `Authorization: Bearer $FORGE_GIT_TOKEN` from " <>
          "`$FORGE_API_URL` + `api_path`, or the `url`."
    }
  end
end
