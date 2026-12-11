defmodule ForgeWeb.Mcp.FilesTest do
  @moduledoc """
  `read_document` by kind (`docs/design/api-and-ui.md` § MCP): an image as an image block, text
  inline and cut on a whole character, anything else as an address that holds no secret, and a file
  whose bytes are gone as not found.
  """

  use Forge.DataCase, tier: :integration

  import Forge.ForgeFixtures

  alias Forge.{Artifacts, Storage}
  alias ForgeWeb.Mcp.Files

  setup do
    original = ForgeTest.Config.get_env(:forge, Forge.Storage, [])

    dir =
      Path.join(
        ForgeTest.Case.tmp_dir(),
        "#{System.pid()}-mcp-files-#{System.unique_integer([:positive])}"
      )

    ForgeTest.Config.put(:forge, Forge.Storage, Keyword.put(original, :dir, dir))

    on_exit(fn ->
      ForgeTest.Config.put(:forge, Forge.Storage, original)
      File.rm_rf!(dir)
    end)

    project = project_fixture()
    %{project: project, ticket: ticket_fixture(%{project: project, number: 4})}
  end

  defp blob!(ticket, name, bytes) do
    key = "mcp-files-test/#{System.unique_integer([:positive])}"
    {:ok, %{hash: hash}} = Storage.put(key, bytes)

    {:ok, version} =
      Artifacts.record_version(ticket.id, name, :blob, {:user, Ecto.UUID.generate()}, %{
        blob_uri: Storage.uri(key),
        content_hash: hash
      })

    {version, key}
  end

  defp read(ctx, name, bytes) do
    {version, key} = blob!(ctx.ticket, name, bytes)
    {Files.read(version, name, ctx.ticket.number, ctx.project.name), key}
  end

  test "a small image is an image block the agent can see, with the address of the file",
       ctx do
    {{:ok, data, [block]}, _key} = read(ctx, "shot.PNG", <<137, 80, 78, 71, 1, 2, 3>>)

    assert block == %{
             "type" => "image",
             "data" => Base.encode64(<<137, 80, 78, 71, 1, 2, 3>>),
             "mimeType" => "image/png"
           }

    assert data.kind == "image" and data.mime_type == "image/png" and data.size == 7

    assert data.api_path ==
             "/tickets/#{URI.encode_www_form(ctx.project.name)}/4/artifacts/shot.PNG/1/raw"

    assert String.ends_with?(data.url, "/api/v1" <> data.api_path)
  end

  test "an image over five MiB is a file, not a block", ctx do
    {{:ok, data, []}, _key} = read(ctx, "big.png", :binary.copy(<<0>>, 5 * 1024 * 1024 + 1))

    assert data.kind == "file"
  end

  test "text comes back whole as content, with no address", ctx do
    {{:ok, data, []}, _key} = read(ctx, "log.txt", "line one\nline two\n")

    assert %{kind: "text", content: "line one\nline two\n", truncated: false} = data
    refute Map.has_key?(data, :api_path)
  end

  test "text over 256 KiB is cut on a whole character and says so, with where the rest is",
       ctx do
    # Two-byte characters after one byte, so the cut at 262,144 bytes lands inside one.
    text = "a" <> String.duplicate("é", 150_000)
    {{:ok, data, []}, _key} = read(ctx, "long.txt", text)

    assert %{kind: "text", truncated: true, content: content, api_path: _} = data
    assert String.valid?(content) and byte_size(content) <= 256 * 1024
    assert String.starts_with?(text, content)
    assert byte_size(content) == 256 * 1024 - 1
  end

  test "text over 1 MiB, bytes that are not text, and a NUL are files", ctx do
    {{:ok, huge, []}, _} = read(ctx, "huge.txt", String.duplicate("a", 1024 * 1024 + 1))
    {{:ok, binary, []}, _} = read(ctx, "tool.bin", <<255, 254, 253>>)
    {{:ok, nul, []}, _} = read(ctx, "nul.txt", "ab\0cd")

    for data <- [huge, binary, nul] do
      assert data.kind == "file" and is_binary(data.api_path)
    end
  end

  test "no answer holds a token", ctx do
    {{:ok, data, _blocks}, _key} = read(ctx, "tool.bin", <<255, 254, 253>>)

    assert data.note =~ "$FORGE_GIT_TOKEN"
    refute inspect(data) =~ ~r/token=|Bearer [A-Za-z0-9]/
  end

  test "a file whose bytes are gone is not found", ctx do
    {version, key} = blob!(ctx.ticket, "gone.txt", "bytes")
    :ok = Storage.delete(key)

    assert Files.read(version, "gone.txt", 4, ctx.project.name) == {:error, :not_found}
  end

  test "a document in the database is the API's own shape, and no blocks", ctx do
    {:ok, version} =
      Artifacts.record_version(
        ctx.ticket.id,
        "plan.md",
        :document,
        {:user, Ecto.UUID.generate()},
        %{content: "# Plan", parse: false}
      )

    assert {:ok, %{content: "# Plan"}, []} = Files.read(version, "plan.md", 4, ctx.project.name)
  end
end
