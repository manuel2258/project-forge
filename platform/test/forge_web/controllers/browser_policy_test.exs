defmodule ForgeWeb.BrowserPolicyTest do
  @moduledoc """
  What the browser is allowed to run and fetch on forge's pages, and what forge serves for the code
  coloured in it (`docs/design/ui.md` § Colour in the browser).

  The highlighter's regular-expression engine is WebAssembly, compiled in the page: the policy gains
  `'wasm-unsafe-eval'` for it and **nothing else** — never `'unsafe-eval'`, which would let any string
  become script — and the highlighter and every grammar are forge's own files, so no source outside
  `'self'` is added either.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Forge.AccountsFixtures

  defp policy(conn), do: conn |> get_resp_header("content-security-policy") |> hd()

  test "a page allows WebAssembly to compile, and does not allow eval" do
    conn = build_conn() |> log_in_user(user_fixture()) |> get("/")
    csp = policy(conn)

    assert csp =~ "script-src 'self' 'unsafe-inline' 'wasm-unsafe-eval';"
    refute csp =~ ~r/'unsafe-eval'/
    # Nothing but forge's own origin is a source of scripts, styles, connections or anything else.
    assert csp =~ "default-src 'self'"
    assert csp =~ "connect-src 'self'"
    refute csp =~ "http"
  end

  test "the page names where the highlighter is, and it is a path on forge's own origin" do
    conn = build_conn() |> log_in_user(user_fixture()) |> get("/")
    body = html_response(conn, 200)

    assert [src] = Regex.run(~r/data-shiki-src="([^"]+)"/, body, capture: :all_but_first)
    assert String.starts_with?(src, "/assets/js/shiki")
  end

  describe "the grammars" do
    test "are served by forge, as scripts" do
      for id <- ["csharp", "vb", "elixir", "cs"] do
        conn = get(build_conn(), "/shiki/langs/#{id}.mjs")

        assert response(conn, 200) =~ "export", id
        assert [type] = get_resp_header(conn, "content-type")
        assert type =~ "javascript"
      end
    end

    test "are a folder's files and nothing outside it" do
      assert get(build_conn(), "/shiki/langs/nope.mjs").status == 404

      # Plug.Static refuses a path that climbs out of the folder, with a 400, before it opens anything.
      for path <- ["/shiki/langs/../../mix.exs", "/shiki/../mix.exs"] do
        assert_error_sent 400, fn -> get(build_conn(), path) end
      end
    end
  end
end
