defmodule ForgeWeb.BodyDecodeLimitTest do
  @moduledoc """
  What the endpoint decodes of a JSON body before any route, token or session sees it. `Plug.Parsers`
  sits above the router, so anyone may make the platform decode up to its 8,000,000 bytes: with Jason
  1.4.5 an 8 MB body of `[1,1,…]` left 185 MiB on the decoding process's heap, with no login
  (CVE-2026-130409). Plug 1.20.5 decodes a body over 250,000 bytes in a process whose heap is capped
  (`max_parse_heap_size`, 4,000,000 words by default) and answers 413 past it.

  The cap must not reach what forge itself takes: a page's value is bounded at 256 KiB
  (`Forge.Pages`), and a dense one, which is the worst case for the decoder, still has to arrive.
  """

  use ForgeWeb.ConnCase, tier: :integration

  @page_value_bytes 256 * 1024

  test "a JSON body too heavy to decode is refused before any route or login", %{conn: conn} do
    # Two million elements: about four megabytes of body, far past the heap the cap allows.
    body = "[" <> String.duplicate("1,", 1_000_000) <> "1]"

    assert_error_sent 413, fn ->
      conn
      |> put_req_header("content-type", "application/json")
      |> post("/api/v1/projects", body)
    end
  end

  describe "a page value at its limit decodes, however dense" do
    # Each is as many elements as fit in 256 KiB, and the answer is the API's own for no token (401),
    # which only the router gives: the body was decoded.
    for {name, value} <- [
          {"one-digit numbers", List.duplicate(1, 131_000)},
          {"empty arrays", List.duplicate([], 87_000)},
          {"empty maps", List.duplicate(%{}, 87_000)},
          {"one-character strings", List.duplicate("a", 65_000)},
          {"a string of newlines", String.duplicate("\n", 131_000)}
        ] do
      @value value
      test name, %{conn: conn} do
        body = Jason.encode!(%{"value" => @value, "counter" => nil})

        # The test states that it is at the limit, not far under it.
        assert byte_size(Jason.encode!(@value)) <= @page_value_bytes
        assert byte_size(Jason.encode!(@value)) > div(@page_value_bytes, 2)

        conn =
          conn
          |> put_req_header("content-type", "application/json")
          |> put("/api/v1/tickets/forge/1/pages/p/data/k", body)

        assert conn.status == 401
      end
    end
  end
end
