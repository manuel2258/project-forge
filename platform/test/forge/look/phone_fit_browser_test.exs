defmodule Forge.Look.PhoneFitBrowserTest do
  @moduledoc """
  **Why end to end.** Whether a button is under a finger is layout: the stylesheet, the
  `.SplitPane` hook measuring the scroller, and the browser's sticky positioning together. Only a
  real Chromium at a phone's size can say what is on top at a point.

  `docs/design/ui.md` § The phone: what is pinned is held to what fits, and the act in it stays in
  sight; while the keyboard is up on a touch screen, the strip steps aside. Each test was seen to
  fail against the code before the change — the hand-back submit 75px below a frame that did not
  scroll, a step's reply box and the ticket's Send under the strip, Approve below the panel's edge,
  the Chats list's send button cut off at the phone's right edge, a job's stream that held the scroll
  at its end with the plan under it, New chat's typed lines under its Start with the keyboard up,
  the keyboard's height on the frame lost at the first keystroke, a project's five views drawn over
  each other at 360 and its filter run off the edge.
  """

  use Forge.DataCase, tier: :e2e

  import ExUnit.CaptureIO, only: [with_io: 1]

  @moduletag :browser
  @moduletag timeout: 120_000

  alias Forge.Look
  alias Forge.Look.{Device, Guard, Setups, Steps}

  setup do
    token = Guard.generate()
    Guard.put_token(token)
    on_exit(fn -> Guard.put_token(nil) end)
    %{token: token}
  end

  # An iPhone SE's window, and the same with its keyboard up: what is left is 524 and 277 tall.
  @short {375, 667}
  @keyboard {375, 420}

  # Whether the point a finger would press — the element's centre — lands on the element itself.
  @tappable """
  const e = document.querySelector(arguments[0])
  if (!e) return 'missing'
  const r = e.getBoundingClientRect()
  const hit = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2)
  return hit === e || e.contains(hit) ? 'tappable' : 'covered by ' + (hit ? hit.className : 'nothing')
  """

  defp tappable(session, css) do
    Look.script(session, "return (function () { #{@tappable} })('#{css}')")
  end

  defp size(session, {w, h}), do: Wallaby.Browser.resize_window(session, w, h)

  defp look(%{users: users, paths: paths}, token, steps) do
    {login, _} = Forge.AccountsFixtures.generate_user_magic_link_token(users["member"])

    calls =
      steps
      |> Enum.with_index(1)
      |> Enum.map(fn
        {source, n} when is_binary(source) ->
          {:ok, [step]} = Steps.parse(source)
          %{step | n: n}

        {fun, n} ->
          %{n: n, text: "call #{n}", op: {:call, fun}}
      end)

    {result, _printed} =
      with_io(fn ->
        Look.run(calls,
          base_url: Forge.TestEndpoint.base_url("localhost"),
          token: token,
          login_token: login,
          paths: paths,
          wait: 3_000
        )
      end)

    assert result == :ok
  end

  test "a taken-over ticket's Hand back stays in reach with the picker open on a short phone", %{
    token: token
  } do
    look(Setups.Takeover.build(), token, [
      fn session -> size(session, @short) end,
      "visit :taken",
      ~s|click "#hand-back-open"|,
      ~s|wait "#hand-back-send"|,
      fn session ->
        assert tappable(session, "#hand-back-send") == "tappable"
        # The band gave way, not the strip under it.
        assert tappable(session, "nav.ui-strip a") == "tappable"
      end
    ])
  end

  test "a ticket's questions keep their Send above the strip on a short phone", %{token: token} do
    look(Setups.Milestones.build(), token, [
      fn session -> size(session, @short) end,
      "visit :asking",
      ~s|wait "#question-pane form button[type=submit]"|,
      fn session ->
        assert tappable(session, "#question-pane form button[type=submit]") == "tappable"
      end
    ])
  end

  test "a step's questions leave the reply box in reach, Approve stays in sight while a note is typed, and the strip steps aside for the keyboard on a touch screen",
       %{token: token} do
    look(Setups.Decision.build(), token, [
      # A chat step with an open question: the card, its Send and the composer under it.
      fn session -> size(session, @short) end,
      "visit :step",
      ~s|wait "#say button[type=submit]"|,
      fn session ->
        assert tappable(session, "#say button[type=submit]") == "tappable"
        assert tappable(session, ".qcard-foot button[type=submit]") == "tappable"
      end,
      # A document approval's panel, with the keyboard up and the note focused.
      "visit :document",
      fn session -> size(session, @keyboard) end,
      ~s|click ".frame-decision .ui-decision-bar button"|,
      ~s|wait ".frame-decision .ui-drop textarea"|,
      fn session ->
        Look.script(
          session,
          "document.querySelector('.frame-decision .ui-drop textarea').focus()"
        )

        assert tappable(session, ".ui-drop-actions button[value=approved]") == "tappable"
      end,
      # The strip: kept for a mouse, which has no keyboard covering anything; stepping aside on a
      # touch screen while a text field has the focus, and back when it loses it.
      "visit :merge",
      ~s|wait "#draft"|,
      fn session ->
        Look.script(session, "document.querySelector('#draft').focus()")
        assert strip(session) == "block"

        touch(session)
        assert Look.script(session, "return matchMedia('(pointer: coarse)').matches")
        Look.script(session, "document.querySelector('#draft').blur()")
        assert strip(session) == "block"
        Look.script(session, "document.querySelector('#draft').focus()")
        assert strip(session) == "none"
        Look.script(session, "document.querySelector('#draft').blur()")
        assert strip(session) == "block"
      end
    ])
  end

  test "the Chats list's start row keeps its send button on a narrow phone", %{token: token} do
    look(Setups.Decision.build(), token, [
      fn session -> size(session, {360, 740}) end,
      "visit /chats",
      ~s|wait "#chat-start button[type=submit]"|,
      fn session ->
        right =
          Look.script(
            session,
            "return document.querySelector('#chat-start button[type=submit]').getBoundingClientRect().right"
          )

        # The frame clips what runs past it, so the page is never wider than the phone and the
        # look's own width check cannot see a control cut off at the edge.
        assert right <= Look.script(session, "return window.innerWidth")
      end
    ])
  end

  test "a job's stream hands the scroll on to the page at its end on a phone", %{token: token} do
    look(Setups.Job.build(), token, [
      fn session -> size(session, @short) end,
      "visit :running",
      ~s|wait "#job-stream"|,
      fn session ->
        # The stream scrolled to its end and to the top of what shows; the plan is under it.
        Look.script(session, """
        const st = document.querySelector('#job-stream'), fc = document.querySelector('#frame-content')
        st.scrollTop = st.scrollHeight
        fc.scrollTop += st.getBoundingClientRect().top - fc.getBoundingClientRect().top
        """)

        before = Look.script(session, "return document.querySelector('#frame-content').scrollTop")

        [x, y] =
          Look.script(session, """
          const r = document.querySelector('#job-stream').getBoundingClientRect()
          return [r.left + r.width / 2, r.top + r.height / 2]
          """)

        for _ <- 1..3 do
          Device.cdp(session, "Input.dispatchMouseEvent", %{
            type: "mouseWheel",
            x: x,
            y: y,
            deltaX: 0,
            deltaY: 200
          })
        end

        Device.until(
          session,
          "return document.querySelector('#frame-content').scrollTop > #{before}",
          "the page to scroll on from the stream's end"
        )
      end
    ])
  end

  test "what is typed with the keyboard up stays above the dock, and the frame keeps the height the keyboard leaves through a patch",
       %{token: token} do
    look(Setups.Attachments.build(), token, [
      fn session -> size(session, @keyboard) end,
      "visit :new_chat",
      ~s|wait "#frame-composer button[type=submit]"|,
      fn session ->
        # The page connected and the dock measured: before that it is the server's page, which
        # nothing types into for long.
        Device.until(
          session,
          "return document.querySelector('#frame-content').style.getPropertyValue('--dock-height')",
          "the dock's height on the scroller"
        )

        # A keyboard over the window is a touch screen's, where Enter ends a line and Send sends.
        touch(session)
        field = Wallaby.Browser.find(session, Wallaby.Query.css("textarea"))
        Wallaby.Element.click(field)

        # Eight lines: more than the box shows, so the browser scrolls the page to the caret,
        # which is at the box's foot, and each keystroke is a `phx-change` patch.
        Wallaby.Element.send_keys(
          field,
          Enum.intersperse(~w(one two three four five six seven eight), :enter)
        )

        Device.until(
          session,
          """
          const box = document.querySelector('textarea').getBoundingClientRect()
          const dock = document.querySelector('#frame-composer').getBoundingClientRect()
          return box.bottom <= dock.top
          """,
          "the box's foot, where the caret is, to be above the dock"
        )
      end,
      # What `.ViewportFrame` does when a keyboard covers the window, which a desktop Chromium
      # cannot be made to do; then a patch, as a keystroke makes one. LiveView fires `phx:update`
      # on the document after each patch it applies.
      fn session ->
        Look.script(session, """
        document.querySelector('#frame').style.height = '300px'
        window.__patches = 0
        document.addEventListener('phx:update', () => window.__patches++)
        """)

        field = Wallaby.Browser.find(session, Wallaby.Query.css("textarea"))
        Wallaby.Element.send_keys(field, [" nine"])
        Device.until(session, "return window.__patches > 0", "a patch")

        assert Look.script(session, "return document.querySelector('#frame').style.height") ==
                 "300px"

        assert Look.script(
                 session,
                 "return document.querySelector('#frame-content').style.getPropertyValue('--dock-height')"
               ) =~ ~r/^\d+px$/
      end
    ])
  end

  # Every label and count of `css`'s elements drawn inside the element itself, as `[]`, or the ones
  # that are not: a tab whose label runs into the next one's, an option cut at the switch's edge.
  @spilled """
  const out = []
  for (const el of document.querySelectorAll(arguments[0])) {
    const box = el.getBoundingClientRect()
    const range = document.createRange()
    range.selectNodeContents(el)
    for (const r of range.getClientRects()) {
      if (r.width && (r.left < box.left - 0.5 || r.right > box.right + 0.5)) {
        out.push(el.textContent.trim().replace(/\\s+/g, ' '))
        break
      }
    }
    if (box.right > innerWidth) out.push(el.textContent.trim().replace(/\\s+/g, ' ') + ' past the edge')
  }
  return out
  """

  defp spilled(session, css),
    do: Look.script(session, "return (function () { #{@spilled} })('#{css}')")

  test "a project's strip and its filter fit a narrow phone, each label and count inside its own tab",
       %{token: token} do
    look(Setups.Milestones.build(), token, [
      fn session -> size(session, {360, 740}) end,
      "visit :project",
      ~s|wait ".project-section-head .ui-seg"|,
      fn session ->
        # Five views with counts, `Tickets 209 · Milestones 4 · …`; four filters, `All 209 · … ·
        # On hold 72`.
        assert length(Wallaby.Browser.all(session, Wallaby.Query.css(".ui-strip-tab"))) == 5
        assert spilled(session, ".ui-strip-tab") == []
        assert spilled(session, ".project-section-head .ui-seg-opt") == []
      end
    ])
  end

  defp touch(session),
    do:
      Device.cdp(session, "Emulation.setTouchEmulationEnabled", %{
        enabled: true,
        maxTouchPoints: 5
      })

  defp strip(session),
    do:
      Look.script(
        session,
        "return getComputedStyle(document.querySelector('.frame-strip')).display"
      )
end
