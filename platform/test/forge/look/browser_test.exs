defmodule Forge.Look.BrowserTest do
  @moduledoc """
  **Why end to end.** A real Chromium and chromedriver driven through the look tool.
  """

  # The one place the gate drives a real Chromium (`docs/design/look.md` § What a look costs). It goes
  # through the code `bin/look` runs, over the shipped setup, so a broken browser setup fails here
  # and not on the next UI ticket. Needs `FORGE_CHROMIUM` and `FORGE_CHROMEDRIVER`, which the
  # devshell sets; without them it fails and says so, rather than skipping.

  use Forge.DataCase, tier: :e2e

  import ExUnit.CaptureIO

  @moduletag :browser
  @moduletag timeout: 120_000

  alias Forge.Look
  alias Forge.Look.{Guard, Setups, Steps}

  @png <<137, 80, 78, 71, 13, 10, 26, 10>>
  setup do
    token = Guard.generate()
    Guard.put_token(token)
    on_exit(fn -> Guard.put_token(nil) end)

    dir =
      Path.join(
        System.tmp_dir!(),
        "#{System.pid()}-forge-look-test-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    built = Setups.Ticket.build()
    {login, _} = Forge.AccountsFixtures.generate_user_magic_link_token(built.users["member"])

    %{
      opts: [
        base_url: base_url(),
        token: token,
        login_token: login,
        paths: built.paths,
        wait: 1_500
      ],
      dir: dir,
      user: built.users["member"]
    }
  end

  # `localhost`, because the test endpoint's configured host is and LiveView refuses a socket whose
  # origin is another; the port is the one this run's endpoint was given (`Forge.TestEndpoint`).
  defp base_url, do: Forge.TestEndpoint.base_url("localhost")

  defp run(source, opts), do: Look.run(elem(Steps.parse(source), 1), opts)

  # Makes `table` unreadable to the page for this test's transaction, without touching the table.
  # A shadow schema first on the `search_path` holds a view of that name with the wrong columns,
  # so the platform's query fails and the page is a 500. `ALTER TABLE … RENAME` did this once and
  # took an exclusive lock on the real table that the sandbox's transaction kept for as long as
  # the test ran, a browser's seconds: every other async test of the partition that touched the
  # table waited behind it, past the pool's 15 s, and failed with `query_canceled` (ticket 100's
  # check log). `SET LOCAL` ends with the transaction like the rest.
  defp break_table!(table) do
    schema = "look_broken_#{System.unique_integer([:positive])}"
    Forge.Repo.query!("CREATE SCHEMA #{schema}")
    Forge.Repo.query!("CREATE VIEW #{schema}.#{table} AS SELECT 1 AS not_a_column")
    Forge.Repo.query!("SET LOCAL search_path TO #{schema}, public")
  end

  test "a logged-in page is shown, acted on, and photographed whole and by element", %{
    opts: opts,
    dir: dir
  } do
    page = Path.join(dir, "ticket-phone.png")
    part = Path.join(dir, "top-bar-phone.png")
    markup = Path.join(dir, "top-bar.html")

    output =
      capture_io(fn ->
        assert :ok ==
                 run(
                   """
                   width phone
                   visit :ticket
                   text ".ui-top-name"
                   click text "Docs"
                   wait text "refinement.md"
                   wait "#tab-docs[aria-current=page]"
                   shot page #{page}
                   shot "#top-bar" #{part}
                   html "#top-bar" #{markup}
                   """,
                   opts
                 )
      end)

    assert output =~ "= Persist the high score table"
    assert output =~ "ok: 9 steps"
    # The browser's own console stays out of the line per step.
    refute output =~ "received diff"
    refute output =~ opts[:token]
    refute output =~ opts[:login_token]
    assert File.read!(page) |> binary_part(0, 8) == @png
    assert File.read!(part) |> binary_part(0, 8) == @png
    # The page is the whole page and the element only itself.
    assert File.stat!(page).size > File.stat!(part).size
    # The element's markup as the browser drew it, for a simulation to start from.
    assert File.read!(markup) =~ ~r/\A<[a-z]+ [^>]*id="top-bar"/
    assert File.read!(markup) =~ "Persist the high score table"
  end

  test "a wait for what never appears fails its step with the reason", %{opts: opts} do
    output =
      capture_io(fn ->
        assert {:failed, 2, "wait .never-there", reason} =
                 run("visit :queue\nwait .never-there", opts)

        assert reason =~ "never-there"
      end)

    assert output =~ "FAILED step 2: wait .never-there"
  end

  test "a page that was not logged in to is not the one asked for", %{opts: opts} do
    # Without the guard's cookie the app answers 403 for every page: nothing of it is drawn.
    # The reason is matched in the pattern, so that a browser that never started leaves the whole
    # tuple as the failure's actual value, which `ForgeTest.Machine` reads as the machine's.
    assert {:could_not_run, "could not log in" <> _ = reason} =
             run("visit :queue", Keyword.put(opts, :token, "wrong"))

    refute reason =~ "wrong\""
  end

  test "a page the server crashes on fails its step, naming what the platform reported", %{
    opts: opts
  } do
    # The table the page reads is not the one it expects for this test's transaction, which rolls
    # that back: the page cannot be drawn, and the browser alone would show an error page it cannot
    # tell from any other.
    break_table!("artifacts")

    output =
      capture_io(fn ->
        assert {:failed, 2, "visit :ticket", reason} = run("width phone\nvisit :ticket", opts)
        assert reason =~ "the platform reported"
        assert reason =~ "500"
      end)

    assert output =~ "FAILED step 2: visit :ticket"
  end

  test "a reason that quotes the token or the login link is redacted", %{opts: opts} do
    # A library's error message quotes the selector it was given, so a step that happens to name
    # a secret would print it. The runner removes both before anything is printed or returned.
    output =
      capture_io(fn ->
        assert {:failed, 2, _text, reason} =
                 run(
                   "visit :queue\nwait \"[data-x='#{opts[:token]}#{opts[:login_token]}']\"",
                   opts
                 )

        assert reason =~ "[redacted]"
        refute reason =~ opts[:token]
        refute reason =~ opts[:login_token]
      end)

    refute output =~ opts[:token]
    refute output =~ opts[:login_token]
  end

  # Pages the app does not have, written under `priv/static/images/` for the length of a test and
  # served by the endpoint's `Plug.Static`, behind the guard like everything else: the failures a
  # look exists to find need a page that has them, and no page of the platform does.
  defp page!(name, html) do
    dir = Path.join(Application.app_dir(:forge, "priv/static/images"), "look-test")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, name), html)
    on_exit(fn -> File.rm_rf!(dir) end)
    "/images/look-test/" <> name
  end

  test "a page wider than a phone fails at phone width and is not asked at desktop width", %{
    opts: opts,
    user: user
  } do
    path = page!("wide.html", ~s|<div style="width:2000px">wide</div>|)

    capture_io(fn ->
      assert {:failed, 2, _, reason} = run("width phone\nvisit #{path}", opts)
      assert reason =~ "wider than the phone viewport"
      # The magic link is single-use, so a second run needs its own.
      {again, _} = Forge.AccountsFixtures.generate_user_magic_link_token(user)
      assert :ok == run("width desktop\nvisit #{path}", Keyword.put(opts, :login_token, again))
    end)
  end

  test "a script error in the page fails the step that loaded it", %{opts: opts} do
    path = page!("boom.html", ~s|<script>throw new Error("look-test-boom")</script>|)

    capture_io(fn ->
      assert {:failed, 1, _, reason} = run("visit #{path}", opts)
      assert reason =~ "look-test-boom"
    end)
  end

  test "a live view that never connects fails the visit", %{opts: opts} do
    path = page!("nolive.html", ~s|<div id="main" data-phx-main></div>|)

    capture_io(fn ->
      assert {:failed, 1, _, "LiveView did not connect"} = run("visit #{path}", opts)
    end)
  end

  test "a click on an outside link does not load it and fails the step that caused it", %{
    opts: opts
  } do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen)
    on_exit(fn -> :gen_tcp.close(listen) end)
    path = page!("outside.html", ~s|<a href="http://127.0.0.1:#{port}/hit">outside</a>|)

    capture_io(fn ->
      assert {:failed, 2, ~s|click text "outside"|, reason} =
               run("visit #{path}\nclick text \"outside\"", opts)

      assert reason =~ "navigated outside the app"
    end)

    # Nothing connected: the proxy sent the request to a port nothing listens on.
    assert {:error, :timeout} = :gen_tcp.accept(listen, 300)
  end

  test "a page the platform cannot draw at login fails the run and is not could-not-run", %{
    opts: opts
  } do
    break_table!("users_tokens")

    output =
      capture_io(fn ->
        assert {:failed, 0, "log in", reason} = run("visit :queue", opts)
        assert reason =~ "the platform reported"
        # The reason quotes the path the browser was on, which holds the login link.
        assert reason =~ "[redacted]"
        refute reason =~ opts[:login_token]
        refute reason =~ opts[:token]
      end)

    assert output =~ "FAILED while logging in"
  end

  test "a login that fails does not print the link it used", %{opts: opts} do
    # An unconfirmed user's link shows a confirmation form and no login form, so the login fails
    # while the browser is still on a path that holds the link.
    {link, _} =
      Forge.AccountsFixtures.generate_user_magic_link_token(
        Forge.AccountsFixtures.unconfirmed_user_fixture()
      )

    assert {:could_not_run, "could not log in" <> _ = reason} =
             run("visit :queue", Keyword.put(opts, :login_token, link))

    assert reason =~ "/users/log-in/[redacted]"
    refute reason =~ link
  end

  test "a relative shot path is relative to where bin/look was run", %{opts: opts, dir: dir} do
    # The task itself runs in `platform/`, so `bin/look` says where it was called from.
    ForgeTest.Config.put(:forge, :look_caller_dir, dir)

    capture_io(fn -> assert :ok == run("visit :queue\nshot page nested/queue.png", opts) end)

    assert File.read!(Path.join(dir, "nested/queue.png")) |> binary_part(0, 8) == @png
  end

  test "a script error on the login page fails the run and is not could-not-run", %{opts: opts} do
    # The login page is the first to load the app's script, so one that throws is a script error
    # on every page: the change's, and not the machine's. The script is broken on a listener of this
    # test's own (`Forge.Look.Device.listen/2`) and not in the built file, which the other partitions
    # of the suite load while this runs.
    {listener, port, _down} =
      Forge.Look.Device.listen(0, %{
        "/assets/js/app.js" => ~s|throw new Error("look-test-login-boom");|
      })

    opts = Keyword.put(opts, :base_url, "http://localhost:#{port}")

    output =
      try do
        capture_io(fn ->
          assert {:failed, 0, "log in", reason} = run("visit :queue", opts)
          assert reason =~ "look-test-login-boom"
          refute reason =~ opts[:login_token]
          refute reason =~ opts[:token]
        end)
      after
        Forge.Look.Device.stop(listener)
      end

    assert output =~ "FAILED while logging in"
    refute output =~ opts[:login_token]
  end

  # -- the frame's transient states (`docs/design/ui.md` § Transient states) --------------------
  #
  # What only a browser can show: the socket dropped, a button moved, a toast's life. Each runs
  # inside the look's own steps as a `{:call, fun}` between them, so the page is the one a look
  # logs in to and checks after every step.

  defp run_with(source, calls, opts) do
    {:ok, steps} = Steps.parse(source)
    n = length(steps)

    calls =
      calls
      |> Enum.with_index(n + 1)
      |> Enum.map(fn {fun, i} -> %{n: i, text: "call #{i}", op: {:call, fun}} end)

    Look.run(steps ++ calls, opts)
  end

  defp until(session, script, what, left \\ 5_000) do
    cond do
      Look.script(session, script) -> :ok
      left <= 0 -> flunk("never became true: " <> what)
      # outside: Chromium
      true -> Process.sleep(50) && until(session, script, what, left - 50)
    end
  end

  # The moved-button guard ignores a press on a button that moved in the last half second
  # (`assets/js/moved_guard.js`), and a page that has just loaded or patched in has moved some.
  defp settle(_session) do
    # outside: Chromium (the guard's half second, which the page runs on its own clock)
    Process.sleep(700)
  end

  @sender "#top-bar button.ui-top-title"
  @look "const l = document.querySelector('#ticket-look'); return l && (l.dataset.since || '')"

  defp rect(session, css) do
    Look.script(
      session,
      "const r = document.querySelector('#{css}').getBoundingClientRect(); " <>
        "return [r.x, r.y, r.width, r.height]"
    )
  end

  test "a lost connection turns the bar red and greys what sends, in place; it comes back", %{
    opts: opts
  } do
    output =
      capture_io(fn ->
        assert :ok ==
                 run_with(
                   "width phone\nvisit :ticket\nwait \"#{@sender}\"",
                   [
                     fn session ->
                       before = rect(session, @sender)

                       assert Look.script(
                                session,
                                "return document.querySelector('#{@sender}').disabled"
                              ) == false

                       # A submit button outside its form, naming it, as the docks draw one.
                       Look.script(
                         session,
                         "const b = document.createElement('button'); b.id = 'probe-sender'; " <>
                           "b.type = 'submit'; b.setAttribute('form', 'probe-form'); " <>
                           "document.querySelector('#top-bar').after(b); return true"
                       )

                       # The look the page was opened with, which the rejoin must not replace.
                       looked = Look.script(session, @look)
                       assert is_binary(looked)

                       Look.script(session, "liveSocket.disconnect(); return true")

                       until(
                         session,
                         "return document.documentElement.dataset.connection === 'lost'",
                         "the bar to say it is not connected"
                       )

                       assert Look.script(
                                session,
                                "return document.querySelector('#probe-sender').disabled"
                              )

                       # What the person reads, not just the attribute: the bar's own title.
                       assert Look.script(
                                session,
                                "return document.querySelector('#top-bar .ui-top-title').innerText"
                              ) =~ "Not connected"

                       assert Look.script(
                                session,
                                "return document.querySelector('#top-bar [data-connection-line]').innerText"
                              ) =~ "last heard"

                       # Greyed out where it stood: the same element, the same place and size.
                       assert Look.script(
                                session,
                                "return document.querySelector('#{@sender}').disabled"
                              )

                       assert rect(session, @sender) == before

                       Look.script(session, "liveSocket.connect(); return true")

                       until(
                         session,
                         "return document.documentElement.dataset.connection !== 'lost' && " <>
                           "!document.querySelector('#{@sender}').disabled",
                         "the bar to come back and the sender to work again"
                       )

                       refute Look.script(
                                session,
                                "return document.querySelector('#top-bar .ui-top-title').innerText"
                              ) =~ "Not connected"

                       # The rejoin was the same visit: it drew from the look it was opened
                       # with, and recorded none (`ui.md` § The end of the pass, and *All*).
                       until(
                         session,
                         "return !!document.querySelector('#ticket-look')",
                         "the rejoined page to carry its look"
                       )

                       assert Look.script(session, @look) == looked
                     end
                   ],
                   opts
                 )
      end)

    assert output =~ "ok: 4 steps"
  end

  # On a desktop the header is the disconnected bar (`docs/design/ui.md`): its words are drawn
  # only while the connection is lost.
  test "a lost connection says so in the desktop header, and stops saying it when back", %{
    opts: opts
  } do
    # What is drawn: an element that is not rendered answers `innerText` with its text anyway.
    offline =
      "const el = document.querySelector('#desktop-header .frame-offline'); " <>
        "return el.checkVisibility() ? el.innerText : ''"

    output =
      capture_io(fn ->
        assert :ok ==
                 run_with(
                   "width desktop\nvisit :ticket\nwait \"#desktop-header\"",
                   [
                     fn session ->
                       refute Look.script(session, offline) =~ "Not connected"

                       Look.script(session, "liveSocket.disconnect(); return true")

                       until(
                         session,
                         "return document.documentElement.dataset.connection === 'lost'",
                         "the header to say it is not connected"
                       )

                       assert Look.script(session, offline) =~ "Not connected"
                       assert Look.script(session, offline) =~ "last heard"

                       Look.script(session, "liveSocket.connect(); return true")

                       until(
                         session,
                         "return document.documentElement.dataset.connection !== 'lost'",
                         "the header to come back"
                       )

                       refute Look.script(session, offline) =~ "Not connected"
                     end
                   ],
                   opts
                 )
      end)

    assert output =~ "ok: 4 steps"
  end

  test "a button that just moved ignores a click, and takes one once it has stayed put", %{
    opts: opts
  } do
    # The app's own script and styles, on a page of nothing else: the guard is the client's.
    path =
      page!("moved.html", """
      <!doctype html><html><head><meta name="csrf-token" content="look">
      <link rel="stylesheet" href="/assets/css/app.css">
      <script defer src="/assets/js/app.js"></script></head>
      <body style="height:3000px"><div style="height:300px"></div><div id="spacer"></div>
      <button id="target" style="width:200px;height:60px"
        onclick="window.clicks = (window.clicks || 0) + 1">Target</button></body></html>
      """)

    click = fn session -> Wallaby.Browser.click(session, Wallaby.Query.css("#target")) end
    clicks = fn session -> Look.script(session, "return window.clicks || 0") end

    capture_io(fn ->
      assert :ok ==
               run_with(
                 "visit #{path}\nwait #target",
                 [
                   fn session ->
                     # Let the guard see where the button is before anything happens.
                     # outside: Chromium
                     Process.sleep(200)

                     # Scrolling is the person's own doing and moves nothing on the page: a
                     # change elsewhere makes the guard look again, and the button is where the
                     # layout had it.
                     Look.script(
                       session,
                       "window.scrollBy(0, 50); document.body.dataset.x = '1'; return true"
                     )

                     click.(session)
                     assert clicks.(session) == 1

                     window = fn session, value ->
                       Look.script(
                         session,
                         "document.documentElement.style.setProperty('--moved-guard', '#{value}'); return true"
                       )
                     end

                     move = fn px ->
                       Look.script(
                         session,
                         "document.getElementById('spacer').style.height = '#{px}px'; return true"
                       )
                     end

                     # The keyboard aims by focus, not by where a thing was drawn.
                     move.(40)
                     Wallaby.Browser.send_keys(session, Wallaby.Query.css("#target"), [:enter])
                     assert clicks.(session) == 2

                     # The window is the page's own `--moved-guard`, 500 ms, and a click that
                     # reaches a loaded machine's browser after that is let through, which is the
                     # guard working and not this test failing. The test holds the window itself:
                     # a minute while the button is fresh, so that the click is ignored whenever
                     # it lands, then a millisecond, so that a click after the pause has stayed put.
                     window.(session, "60s")
                     move.(80)
                     click.(session)
                     assert clicks.(session) == 2

                     window.(session, "1ms")
                     # outside: Chromium
                     Process.sleep(50)
                     click.(session)
                     assert clicks.(session) == 3
                   end
                 ],
                 opts
               )
    end)
  end

  # The side column of a ticket and a chat is the person's to resize (`docs/design/ui.md` § Three
  # layouts): the width is one value in this browser, kept across a reload and another chat, held
  # to the column's and the content's minimums whatever is stored, and there is no line to drag
  # on a screen too narrow for columns. Synthetic events, because the hook listens on the window
  # rather than capturing a pointer, so a script can drive it.
  describe "the resizable side column" do
    setup %{opts: opts} do
      built = Setups.Chats.build()
      {login, _} = Forge.AccountsFixtures.generate_user_magic_link_token(built.users["member"])
      %{opts: Keyword.merge(opts, login_token: login, paths: built.paths), built: built}
    end

    defp aside_width(session),
      do:
        Look.script(
          session,
          "return Math.round(document.getElementById('frame-aside').getBoundingClientRect().width)"
        )

    defp main_width(session),
      do:
        Look.script(
          session,
          "return Math.round(document.querySelector('.frame-main').getBoundingClientRect().width)"
        )

    defp stored(session),
      do: Look.script(session, "return localStorage.getItem('forge:aside-width')")

    defp on_handle(session, source),
      do:
        Look.script(
          session,
          "const h = document.getElementById('frame-aside-handle'); " <> source
        )

    defp ready(session, what) do
      until(
        session,
        "const h = document.getElementById('frame-aside-handle'); return !!h && h.hasAttribute('aria-valuenow')",
        what
      )
    end

    defp key(session, name, shift \\ false) do
      on_handle(
        session,
        "h.dispatchEvent(new KeyboardEvent('keydown', {key: '#{name}', shiftKey: #{shift}, bubbles: true, cancelable: true})); return true"
      )
    end

    defp reload(session) do
      Look.script(session, "location.reload(); return true")
      # outside: Chromium
      Process.sleep(300)
      ready(session, "the page to come back")
    end

    test "the line moves with the keys and the pointer, is kept, and is held to its limits", %{
      opts: opts,
      built: built
    } do
      capture_io(fn ->
        assert :ok ==
                 run_with(
                   "width wide\nvisit :step_ticket",
                   [
                     fn session ->
                       ready(session, "the handle")
                       assert aside_width(session) == 400

                       assert on_handle(session, "return h.getAttribute('aria-valuenow')") ==
                                "400"

                       assert stored(session) == nil

                       # Left widens; Shift moves by more.
                       key(session, "ArrowLeft")
                       key(session, "ArrowLeft")
                       assert aside_width(session) == 432
                       assert stored(session) == "432"

                       assert on_handle(session, "return h.getAttribute('aria-valuenow')") ==
                                "432"

                       key(session, "ArrowRight", true)
                       assert aside_width(session) == 368
                       assert stored(session) == "368"

                       # `aria-valuemax` is what leaves the content 34rem (544px at the root's 16).
                       assert on_handle(session, "return Number(h.getAttribute('aria-valuemax'))") ==
                                Look.script(
                                  session,
                                  "return Math.floor(document.querySelector('.frame-columns').getBoundingClientRect().width) - 544"
                                )

                       # A patch of the page leaves the two attributes the hook keeps: Docs is a
                       # patch, and the server's markup has neither of them.
                       Look.script(
                         session,
                         "document.getElementById('tab-docs').click(); return true"
                       )

                       until(session, "return !!document.getElementById('docs')", "Docs to open")

                       assert on_handle(session, "return h.getAttribute('aria-valuenow')") ==
                                "368"

                       assert on_handle(session, "return h.hasAttribute('aria-valuemax')") == true

                       # A reload draws it at once: the early script, not the hook, set it.
                       reload(session)
                       assert aside_width(session) == 368

                       assert Look.script(
                                session,
                                "return document.documentElement.style.getPropertyValue('--frame-aside-width')"
                              ) == "368px"

                       # One width for every ticket and chat.
                       Look.script(
                         session,
                         "location.href = '#{built.paths["responding"]}'; return true"
                       )

                       # outside: Chromium
                       Process.sleep(300)
                       ready(session, "another chat's handle")
                       assert aside_width(session) == 368

                       # A drag moves the line with the pointer: the column's left edge follows it.
                       Look.script(
                         session,
                         """
                         const h = document.getElementById('frame-aside-handle');
                         const x = document.getElementById('frame-aside').getBoundingClientRect().left;
                         h.dispatchEvent(new PointerEvent('pointerdown', {button: 0, clientX: x, bubbles: true, cancelable: true}));
                         window.dispatchEvent(new PointerEvent('pointermove', {clientX: x - 100}));
                         window.dispatchEvent(new PointerEvent('pointerup', {clientX: x - 100}));
                         return true
                         """
                       )

                       assert aside_width(session) == 468
                       assert stored(session) == "468"

                       # Only the primary button drags: a press of another one and a move leave
                       # the column where it is.
                       Look.script(
                         session,
                         """
                         const h = document.getElementById('frame-aside-handle');
                         const x = document.getElementById('frame-aside').getBoundingClientRect().left;
                         h.dispatchEvent(new PointerEvent('pointerdown', {button: 2, clientX: x, bubbles: true, cancelable: true}));
                         window.dispatchEvent(new PointerEvent('pointermove', {clientX: x - 60}));
                         window.dispatchEvent(new PointerEvent('pointerup', {clientX: x - 60}));
                         return true
                         """
                       )

                       assert aside_width(session) == 468

                       # A second press before the first is released (two fingers) is one drag:
                       # after the release nothing follows the pointer.
                       Look.script(
                         session,
                         """
                         const h = document.getElementById('frame-aside-handle');
                         const x = document.getElementById('frame-aside').getBoundingClientRect().left;
                         h.dispatchEvent(new PointerEvent('pointerdown', {button: 0, clientX: x, bubbles: true, cancelable: true}));
                         h.dispatchEvent(new PointerEvent('pointerdown', {button: 0, clientX: x, bubbles: true, cancelable: true}));
                         window.dispatchEvent(new PointerEvent('pointerup', {clientX: x}));
                         window.dispatchEvent(new PointerEvent('pointermove', {clientX: x - 80}));
                         return true
                         """
                       )

                       assert aside_width(session) == 468

                       assert on_handle(session, "return h.hasAttribute('data-dragging')") ==
                                false

                       # Double click puts it back.
                       on_handle(
                         session,
                         "h.dispatchEvent(new MouseEvent('dblclick', {bubbles: true})); return true"
                       )

                       assert aside_width(session) == 400
                       assert stored(session) == nil

                       assert on_handle(session, "return h.getAttribute('aria-valuenow')") ==
                                "400"

                       # Never narrower than 360px, and the content never narrower than 34rem
                       # (544px at the root's 16): a stored width from a larger window, or a
                       # hand-edited one, is held to both when drawn.
                       Look.script(
                         session,
                         "localStorage.setItem('forge:aside-width', '5000'); return true"
                       )

                       reload(session)
                       assert aside_width(session) >= 360
                       assert main_width(session) >= 544

                       # Both fit side by side: the column was not left at 5000px, past the edge.
                       assert aside_width(session) + main_width(session) <=
                                Look.script(
                                  session,
                                  "return Math.round(document.querySelector('.frame-columns').getBoundingClientRect().width)"
                                )

                       Look.script(
                         session,
                         "localStorage.setItem('forge:aside-width', '10'); return true"
                       )

                       reload(session)
                       assert aside_width(session) == 360

                       # Not a whole number: ignored, the default stands.
                       Look.script(
                         session,
                         "localStorage.setItem('forge:aside-width', '12abc'); return true"
                       )

                       reload(session)
                       assert aside_width(session) == 400
                     end
                   ],
                   opts
                 )
      end)
    end

    test "a portrait screen has no line to drag", %{opts: opts} do
      capture_io(fn ->
        assert :ok ==
                 run_with(
                   "width portrait\nvisit :step_ticket\nwait \"#title-row\"",
                   [
                     fn session ->
                       assert Look.script(
                                session,
                                "return document.getElementById('frame-aside-handle').checkVisibility()"
                              ) == false
                     end
                   ],
                   opts
                 )
      end)
    end
  end

  test "a toast clears itself: gone 4.5 s after logging out put it there", %{opts: opts} do
    log_out = """
    const form = document.createElement("form")
    form.method = "post"
    form.action = "/users/log-out"
    for (const [name, value] of [["_method", "delete"],
         ["_csrf_token", document.querySelector("meta[name='csrf-token']").content]]) {
      const input = document.createElement("input")
      input.type = "hidden"; input.name = name; input.value = value
      form.appendChild(input)
    }
    document.body.appendChild(form)
    form.submit()
    return true
    """

    capture_io(fn ->
      assert :ok ==
               run_with(
                 "width phone\nvisit :queue",
                 [
                   fn session ->
                     Look.script(session, log_out)

                     until(
                       session,
                       "const t = document.querySelector('#toast'); " <>
                         "return !!t && t.innerText.includes('Logged out')",
                       "the toast to show"
                     )

                     # outside: Chromium
                     Process.sleep(4_500)

                     assert Look.script(
                              session,
                              "return document.querySelector('#toast') === null"
                            )
                   end
                 ],
                 opts
               )
    end)
  end

  # The steps and the calls in the order given: a string is a step list, a function a call. The
  # test below must act on the page between its steps, which `run_with/3` (steps, then calls) cannot.
  defp run_in_order(items, opts) do
    {steps, _n} =
      Enum.flat_map_reduce(items, 1, fn
        source, n when is_binary(source) ->
          {:ok, parsed} = Steps.parse(source)
          numbered = Enum.with_index(parsed, n) |> Enum.map(fn {step, i} -> %{step | n: i} end)
          {numbered, n + length(parsed)}

        fun, n ->
          {[%{n: n, text: "call #{n}", op: {:call, fun}}], n + 1}
      end)

    Look.run(steps, opts)
  end

  # The ticket's text on Steps (`docs/design/ui.md` § Steps, ticket 80): what only a browser can say —
  # that the text is cut at twelve lines, that the picture below the cut is not fetched, that the
  # control opens it, and that open it stays through a patch and a reconnect. Over `TicketText`,
  # as its member. Its pictures are the setup's two PNGs: `top.png` in the first lines, `below.png` past the cut.
  @cut """
  const t = document.querySelector('#ticket-text'); const d = t.querySelector('.doc')
  const toggle = t.querySelector('[data-cut-toggle]')
  return {
    long: t.hasAttribute('data-long'), open: t.hasAttribute('data-open'),
    client: d.clientHeight, scroll: d.scrollHeight,
    line: parseFloat(getComputedStyle(d).lineHeight),
    shown: getComputedStyle(toggle).display !== 'none', label: toggle.innerText
  }
  """
  @below "return performance.getEntriesByType('resource').some(e => e.name.includes('below.png'))"

  test "a long ticket text is cut, opens, stays open through a patch and a reconnect", %{
    opts: opts
  } do
    built = Setups.TicketText.build()
    member = built.users["member"]
    {login, _} = Forge.AccountsFixtures.generate_user_magic_link_token(member)
    opts = Keyword.merge(opts, login_token: login, paths: built.paths)

    [_, name, number] = Regex.run(~r{/tickets/(look-text[^/]*)/(\d+)$}, built.paths["long"])
    {ticket, _project} = Forge.Tickets.fetch!(name, number)

    cut? = fn %{"client" => client, "line" => line} -> abs(client - 12 * line) <= 1 end

    capture_io(fn ->
      assert :ok ==
               run_in_order(
                 [
                   "width phone\nvisit :long\nwait \"#ticket-text[data-long]\"",
                   fn session ->
                     seen = Look.script(session, @cut)
                     assert cut?.(seen)
                     assert seen["scroll"] > seen["client"]
                     assert seen["shown"] and seen["label"] == "Show the whole text"

                     # Clipped and lazy: the picture below the cut is not fetched, the one above is.
                     # outside: Chromium
                     Process.sleep(300)
                     refute Look.script(session, @below)
                   end,
                   ~s|click "[data-cut-toggle]"|,
                   fn session ->
                     seen = Look.script(session, @cut)
                     assert seen["open"] and seen["scroll"] == seen["client"]
                     assert seen["label"] == "Show less"

                     # A picture is fetched when it comes near the window, and what stands above the
                     # text decides where that is: it is scrolled to, as a person reading on would.
                     Look.script(
                       session,
                       "const i = document.querySelectorAll('#ticket-text img'); i[i.length - 1]?.scrollIntoView(); return true"
                     )

                     until(session, @below, "the picture below the cut to be fetched")
                   end,
                   # A new version patched in: the text is still open.
                   fn session ->
                     {:ok, _} =
                       Forge.Operator.edit(
                         ticket,
                         member,
                         "ticket",
                         "# Checkout drops the order\n\nPATCHED-IN\n\n" <>
                           String.duplicate("a line\n\n", 40)
                       )

                     until(
                       session,
                       "return document.querySelector('#ticket-text').innerText.includes('PATCHED-IN')",
                       "the new version to be drawn"
                     )

                     assert Look.script(session, @cut)["open"]
                   end,
                   # A reconnect: still open.
                   fn session ->
                     Look.script(session, "liveSocket.disconnect(); return true")

                     until(
                       session,
                       "return document.documentElement.dataset.connection === 'lost'",
                       "the page to say it is not connected"
                     )

                     Look.script(session, "liveSocket.connect(); return true")

                     until(
                       session,
                       "return document.documentElement.dataset.connection !== 'lost' && " <>
                         "!document.querySelector('#{@sender}').disabled",
                       "the page to come back"
                     )

                     assert Look.script(session, @cut)["open"]
                   end,
                   ~s|click "[data-cut-toggle]"|,
                   fn session ->
                     seen = Look.script(session, @cut)
                     refute seen["open"]
                     assert cut?.(seen) and seen["label"] == "Show the whole text"
                     # The same twelve lines on a desktop.
                     Wallaby.Browser.resize_window(session, 1280, 800)
                     until(session, "return innerWidth > 1200", "the window to be wide")
                     assert cut?.(Look.script(session, @cut))

                     Look.script(
                       session,
                       "location.href = '#{built.paths["short"]}'; return true"
                     )

                     until(
                       session,
                       "return !!document.querySelector('#ticket-text[phx-hook]') && " <>
                         "document.querySelector('#ticket-text').innerText.includes('Two.')",
                       "the short text to be drawn"
                     )

                     # A text that fits shows whole, with no control.
                     # outside: Chromium
                     Process.sleep(300)
                     seen = Look.script(session, @cut)
                     refute seen["long"] or seen["shown"]
                     assert seen["scroll"] <= seen["client"]
                   end
                 ],
                 opts
               )
    end)
  end

  # The times of Later's menu are the device's (`docs/design/ui.md` § Snoozing, ticket 106): the
  # clock on each row, the moment the pressed row sends, and *This evening* hidden from 18:00 are
  # worked out by the `.SnoozeMenu` hook from the browser's own clock, which no ExUnit test can
  # run. Compared with the same clock read in the page within a minute either side (the menu's times
  # are made when it opens and this reads later, which a gate on a busy machine let cross a minute),
  # so no time zone is assumed.
  # (Driving the browser's time zone or clock was not tried: what is checked holds in whichever
  # zone the browser is in, which the 18:00 rule is compared with in the page itself.)
  @menu_times """
  const pad = (n) => String(n).padStart(2, '0')
  const clock = (d) => pad(d.getHours()) + ':' + pad(d.getMinutes())
  const text = (c) => document.querySelector('#queue-later-menu [data-at=' + c + ']').textContent
  const now = new Date()
  const soon = new Date(now.getTime() + 60e3)
  const before = new Date(now.getTime() - 60e3)
  const evening = document.querySelector('#queue-later-menu [data-choice=evening]')
  return {
    hour: text('hour'), four: text('four_hours'),
    hours: [before, now, soon].map((d) => clock(new Date(d.getTime() + 3600e3))),
    fours: [before, now, soon].map((d) => clock(new Date(d.getTime() + 4 * 3600e3))),
    evening_hidden: evening.hidden, late: now.getHours() >= 18 || soon.getHours() >= 18,
    early: now.getHours() < 18 && soon.getHours() < 18
  }
  """

  test "Later's menu: each row's clock time, the moment sent, a past time refused, evening hidden after 18:00",
       %{opts: opts} do
    built = Setups.Snooze.build()
    {login, _} = Forge.AccountsFixtures.generate_user_magic_link_token(built.users["member"])
    opts = Keyword.merge(opts, login_token: login, paths: built.paths)

    capture_io(fn ->
      assert :ok ==
               run_in_order(
                 [
                   "width desktop\nvisit :queue\nwait \"#queue-later\"",
                   &settle/1,
                   ~s|click "#queue-later"|,
                   ~s|wait "#queue-later-menu"|,
                   fn session ->
                     seen = Look.script(session, @menu_times)
                     assert seen["hour"] in seen["hours"]
                     assert seen["four"] in seen["fours"]
                     # Hidden exactly when the browser's own hour is 18 or later.
                     if seen["early"], do: refute(seen["evening_hidden"])
                     if seen["late"], do: assert(seen["evening_hidden"])

                     # Reads what the hook writes into the form as it is sent.
                     Look.script(
                       session,
                       "document.getElementById('queue-later-form').addEventListener('submit', " <>
                         "(e) => { window.__until = e.target.querySelector('[name=until]').value; " <>
                         "window.__sent = Date.now() }); return true"
                     )
                   end,
                   &settle/1,
                   ~s|click "#queue-later-menu button[data-choice=hour]"|,
                   fn session ->
                     until(session, "return !!window.__until", "the moment to be written")
                     seen = Look.script(session, "return [window.__until, window.__sent]")
                     [moment, sent] = seen
                     {:ok, at, 0} = DateTime.from_iso8601(moment)
                     ms = DateTime.to_unix(at, :millisecond) - sent
                     # An hour on, to within the minute the page took to send it.
                     assert abs(ms - 3_600_000) < 60_000

                     # The server's answer closes the menu and moves on to the next item. Until it
                     # has come, `#queue-later` is the old item's, and a press on it lands before
                     # the patch and is closed by it (a gate on a busy machine took over 700 ms).
                     until(
                       session,
                       "return !document.getElementById('queue-later-menu')",
                       "the menu to be closed by the answer",
                       20_000
                     )
                   end,
                   # The next item's *Later* has the id of this one's, so waiting for the button is
                   # met by the old one before the server has answered, and a press on it then
                   # lands on a page that is about to be patched (ticket 126's gate run). The
                   # answer has come when the menu, which the choice folds in the same render as
                   # it moves on, is gone.
                   fn session ->
                     until(
                       session,
                       "return !document.getElementById('queue-later-menu')",
                       "the menu to fold once the server has answered the choice"
                     )
                   end,
                   # The next item: a time in the past is said in the menu and nothing moves. The item
                   # just snoozed has a `#queue-later` too, so the menu's folding is what says the
                   # reply is drawn. A settle that began before it could end within half a second of
                   # the next item's buttons moving, and the press would be swallowed.
                   fn session ->
                     until(
                       session,
                       "return !document.querySelector('#queue-later-menu')",
                       "the next item to be drawn"
                     )
                   end,
                   ~s|wait "#queue-later"|,
                   &settle/1,
                   ~s|click "#queue-later"|,
                   ~s|wait "#queue-later-menu"|,
                   &settle/1,
                   ~s|click "#queue-later-menu button[aria-expanded]"|,
                   ~s|wait "#queue-later-at"|,
                   fn session ->
                     Look.script(
                       session,
                       "document.getElementById('queue-later-at').value = '2020-01-01T10:00'; return true"
                     )
                   end,
                   &settle/1,
                   ~s|click "#queue-later-menu .snooze-pick button[type=submit]"|,
                   ~s|wait text "Pick a date and time in the future."|
                 ],
                 opts
               )
    end)
  end

  # The ticket page's entry, *Snooze ▴*, is in the row of actions at the head of the details panel
  # that drops from the title:
  # a press on it opens the menu there, which the LiveView tests cannot say (the panel is hidden
  # until opened, and a browser's click goes through the moved-button guard). On a window tall
  # enough for the whole panel: at 1280×800 the panel runs past the window's foot, where no click
  # reaches (the panel's own scroll does not bring its foot into the window), which every button
  # at the foot of the details has always met.
  test "Snooze opens its menu from the details panel", %{opts: opts} do
    built = Setups.Snooze.build()
    {login, _} = Forge.AccountsFixtures.generate_user_magic_link_token(built.users["member"])
    opts = Keyword.merge(opts, login_token: login, paths: built.paths)

    capture_io(fn ->
      assert :ok ==
               run_in_order(
                 [
                   "width portrait\nvisit :ticket\nwait \".frame-h1 button\"",
                   # The moved-button guard ignores a press on a page that has only just come in.
                   &settle/1,
                   ~s|click ".frame-h1 button"|,
                   ~s|wait "#ticket-snooze"|,
                   &settle/1,
                   ~s|click "#ticket-snooze"|,
                   ~s|wait "#ticket-snooze-menu"|,
                   ~s|wait "#ticket-snooze-menu button[data-choice=forever]"|
                 ],
                 opts
               )
    end)
  end

  test "Wallaby's chromedrivers are forge's own pool of two, not one to a scheduler" do
    assert {:ok, _started} = Look.start_wallaby()

    # Reads the pool and nothing else: the scheduler count is the VM's, and another module's first
    # browser test may be inside the moment `start_wallaby/0` has it lowered (every module is async),
    # so a test that read it would be reading what another test writes. That the count is put back is
    # not asserted for the same reason; it is the `after` of `start_wallaby/0`.
    assert PartitionSupervisor.partitions(Wallaby.Chromedrivers) == 2

    # Wallaby's own pool, whose servers give a chromedriver ten seconds, is gone from its supervisor
    # and forge's, whose servers give it longer, is there.
    ids =
      for {id, pid, _type, _modules} <- Supervisor.which_children(Wallaby.Driver.Supervisor),
          into: %{},
          do: {id, pid}

    assert is_pid(ids[:forge_chromedrivers])
    refute Map.has_key?(ids, Wallaby.Chromedrivers)
  end
end
