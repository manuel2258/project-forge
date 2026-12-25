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
  each other at 360 and its filter run off the edge, a step's long document cut off at the foot of
  its column on a wide window.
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

  # Where each element is, for a failure to say: `selector => [top, bottom, left, right]` (rounded),
  # and the window's height. A failing layout assertion is read from this and not guessed at.
  defp placed(session, selectors) do
    Look.script(session, """
    return (function (selectors) {
      const out = {window: innerHeight}
      for (const css of selectors) {
        out[css] = [...document.querySelectorAll(css)].slice(0, 6).map(e => {
          const r = e.getBoundingClientRect()
          return [Math.round(r.top * 10) / 10, Math.round(r.bottom * 10) / 10, Math.round(r.left), Math.round(r.right)]
        })
      }
      return out
    })(#{Jason.encode!(selectors)})
    """)
  end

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

    # The actual value on the right, and no message (which drops the operands): a could-not-run
    # is then the machine's (`ForgeTest.Machine`).
    assert :ok == result
  end

  # A band's geometry (`docs/design/ui.md` § The ticket, `ForgeWeb.UI.Feedback.band/1`): the text is
  # one run, the buttons are the grid's second column. Where the band is, how tall its text is, where
  # each line of it starts, and where the buttons are against the band.
  @band """
  const band = document.querySelector('#hold-band')
  if (!band) return 'no band'
  const text = band.querySelector('.ui-band-text')
  const actions = band.querySelector('.ui-band-actions')
  const b = band.getBoundingClientRect()
  const t = text.getBoundingClientRect()
  const a = actions.getBoundingClientRect()
  const range = document.createRange()
  range.selectNodeContents(text)
  const lefts = [...new Set([...range.getClientRects()].filter(r => r.width).map(r => Math.round(r.top)))]
    .map(top => Math.min(...[...range.getClientRects()].filter(r => r.width && Math.round(r.top) === top).map(r => r.left)))
  return {
    lines: lefts.length,
    firstLeft: lefts[0], lastLeft: lefts[lefts.length - 1], textLeft: t.left,
    actionsRight: a.right, width: innerWidth,
    bandMiddle: (b.top + b.bottom) / 2, actionsMiddle: (a.top + a.bottom) / 2,
    scrollWidth: document.documentElement.scrollWidth
  }
  """

  defp band(session), do: Look.script(session, "return (function () { #{@band} })()")

  test "a band is one line with its button at the right and centred, and a long text wraps under the bold words",
       %{token: token} do
    # A short text on a phone: one line, Release at the right end.
    look(Setups.Milestones.build(), token, [
      fn session -> size(session, {412, 915}) end,
      "visit :held_idle",
      ~s|wait "#hold-band .ui-band-actions"|,
      fn session ->
        band = band(session)
        assert band["lines"] == 1

        assert abs(band["actionsMiddle"] - band["bandMiddle"]) <= 1.0,
               inspect(
                 placed(session, [
                   "#hold-band",
                   "#hold-band > *",
                   "#hold-band .ui-band-actions > *"
                 ])
               )

        assert band["width"] - band["actionsRight"] <= 20
        assert band["scrollWidth"] <= band["width"]
      end
    ])

    # A take-over's text is longer than a phone's line: it wraps under the bold words, and the
    # button stays at the right, centred on the band.
    look(Setups.Takeover.build(), token, [
      fn session -> size(session, @short) end,
      "visit :taken",
      ~s|wait "#hold-band .ui-band-actions"|,
      fn session ->
        band = band(session)
        assert band["lines"] >= 2
        assert_in_delta band["firstLeft"], band["textLeft"], 1.0
        assert_in_delta band["lastLeft"], band["textLeft"], 1.0
        assert_in_delta band["actionsMiddle"], band["bandMiddle"], 1.0
        assert band["width"] - band["actionsRight"] <= 20
        assert band["scrollWidth"] <= band["width"]
        assert tappable(session, "#takeover-fetch-copy") == "tappable"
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
      # The bar is at the foot and moved with the window: a press on a button that moved in the
      # last half second is ignored (`assets/js/moved_guard.js`), so the page is let settle.
      # outside: Chromium (the moved-button guard's half second, which the page runs on its own clock)
      fn _session -> Process.sleep(700) end,
      ~s|click "#way-bar #way-other"|,
      ~s|wait "#way-sheet textarea"|,
      fn session ->
        Look.script(session, "document.querySelector('#way-sheet textarea').focus()")

        assert tappable(session, "#way-take") == "tappable"
      end,
      # The strip: kept for a mouse and for a field with the focus and no keyboard (Android's back
      # gesture closes the keyboard and leaves the focus); stepping aside on a touch screen while a
      # field has the focus **and** the window is shorter than it was; back when the keyboard goes
      # with the focus kept, and when the focus goes.
      fn session -> size(session, @short) end,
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
        # outside: Chromium (the hook's frame after a focus, which no event announces)
        Process.sleep(100)
        assert strip(session) == "block"

        size(session, @keyboard)

        Device.until(
          session,
          "return !!document.querySelector('#frame[data-keyboard]')",
          "the keyboard"
        )

        assert strip(session) == "none"

        size(session, @short)

        Device.until(
          session,
          "return !document.querySelector('#frame[data-keyboard]')",
          "no keyboard"
        )

        assert Look.script(session, "return document.activeElement.id") == "draft"
        assert strip(session) == "block"

        size(session, @keyboard)

        Device.until(
          session,
          "return !!document.querySelector('#frame[data-keyboard]')",
          "the keyboard"
        )

        Look.script(session, "document.querySelector('#draft').blur()")

        Device.until(
          session,
          "return !document.querySelector('#frame[data-keyboard]')",
          "no keyboard"
        )

        assert strip(session) == "block"
      end
    ])
  end

  # The foot of what is visible: where the dock ends, where the strip begins, how tall the window is.
  @foot """
  const rect = (css) => document.querySelector(css)?.getBoundingClientRect()
  const dock = rect('#frame-composer')
  const strip = rect('.frame-strip')
  const visible = strip && getComputedStyle(document.querySelector('.frame-strip')).display !== 'none'
  return {dock: dock && dock.bottom, strip: visible ? strip.top : null, window: innerHeight}
  """

  defp foot(session), do: Look.script(session, "return (function () { #{@foot} })()")

  test "a step's dock stays at the foot of what is visible while the content is scrolled, with and without the keyboard",
       %{token: token} do
    look(Setups.Decision.build(), token, [
      # The width stays: a turn of the phone is a new tallest, not a keyboard.
      fn session -> size(session, @short) end,
      "visit :step",
      ~s|wait "#say button[type=submit]"|,
      fn session ->
        # The page is scrolled by hand and by the wheel, as a thumb and a mouse would.
        Look.script(session, "document.querySelector('#frame-content').scrollTop = 99999")

        Device.cdp(session, "Input.dispatchMouseEvent", %{
          type: "mouseWheel",
          x: 200,
          y: 300,
          deltaX: 0,
          deltaY: 600
        })

        # outside: Chromium (the page's own scroll and layout settling after an input event)
        Process.sleep(200)
        %{"dock" => dock, "strip" => strip} = foot(session)
        assert_in_delta dock, strip, 1.5

        assert Look.script(session, "return document.querySelector('#frame-content').scrollTop") ==
                 0
      end,
      fn session ->
        touch(session)
        size(session, @keyboard)
        Look.script(session, "document.querySelector('#draft').focus()")

        Device.until(
          session,
          "return !!document.querySelector('#frame[data-keyboard]')",
          "the keyboard"
        )

        # outside: Chromium (the page's own scroll and layout settling after an input event)
        Process.sleep(200)
        %{"dock" => dock, "strip" => strip, "window" => window} = foot(session)
        assert strip == nil
        # Directly on the keyboard: no band between the foot bar and what the keyboard leaves.
        assert_in_delta dock, window, 1.5

        where =
          placed(session, [
            "#frame-composer",
            "#way-bar",
            "#way-other",
            ".qcard",
            "#say",
            "#say button[type=submit]"
          ])

        # Criterion 13: the reply box above the foot bar, the foot bar on the keyboard, both in sight.
        assert tappable(session, "#say button[type=submit]") == "tappable", inspect(where)
        assert tappable(session, "#way-other") == "tappable", inspect(where)

        %{"bar" => bar, "say" => say} =
          Look.script(session, """
          const top = (css) => document.querySelector(css).getBoundingClientRect()
          return {bar: {top: top('#way-bar').top, bottom: top('#way-bar').bottom}, say: {bottom: top('#say').bottom}}
          """)

        assert_in_delta bar["bottom"], window, 1.5
        assert say["bottom"] <= bar["top"] + 1.5, inspect(where)
      end
    ])
  end

  # The document beside a chat step, drawn from 1440px (ticket 129). How far each scroller has
  # gone: the column's, the frame's, and every one in the middle that has something to scroll (a
  # conversation's is `#messages-pane`), by id or class.
  @aside_state """
  const last = [...document.querySelectorAll('#aside-document p')].pop()
  return {
    aside: document.querySelector('#frame-aside').scrollTop,
    frame: document.querySelector('#frame-content').scrollTop,
    middle: [...document.querySelectorAll('.frame-main, .frame-main *')]
      .filter(e => e.scrollHeight > e.clientHeight + 1 && /auto|scroll/.test(getComputedStyle(e).overflowY))
      .map(e => [e.id || e.className, e.scrollTop]),
    lastBottom: last && last.getBoundingClientRect().bottom, lastText: last && last.textContent,
    window: innerHeight
  }
  """

  defp aside_state(session),
    do: Look.script(session, "return (function () { #{@aside_state} })()")

  @docked ["#frame-composer", "#say", "#way-bar", "#frame-aside-handle"]

  # The column at its end, or the frame's scroller moved in its place (which the assertions that
  # follow refuse). Where neither moves, this never becomes true and the test says so.
  @scrolled_aside """
  const aside = document.querySelector('#frame-aside')
  return aside.scrollTop >= aside.scrollHeight - aside.clientHeight - 1
    || document.querySelector('#frame-content').scrollTop > 0
  """

  # The wheel over the column's middle, as a mouse's: `dy` down it, or up where it is negative.
  defp wheel(session, dy) do
    %{"x" => x, "y" => y} =
      Look.script(session, """
      const r = document.querySelector('#frame-aside').getBoundingClientRect()
      return {x: Math.round(r.left + r.width / 2), y: Math.round(r.top + r.height / 2)}
      """)

    Device.cdp(session, "Input.dispatchMouseEvent", %{
      type: "mouseWheel",
      x: x,
      y: y,
      deltaX: 0,
      deltaY: dy
    })
  end

  # Scrolls the column to its end.
  defp scroll_aside(session, how) do
    ask_to_scroll(session, how)
    Device.until(session, @scrolled_aside, "the column at its end (#{how})")
  end

  defp ask_to_scroll(session, :wheel), do: wheel(session, 100_000)

  # The same by key: End with *Open ›* focused, a real key event as a keyboard sends it.
  defp ask_to_scroll(session, :keys) do
    Look.script(session, "document.querySelector('#aside-document a').focus(); return true")

    for type <- ["rawKeyDown", "keyUp"] do
      Device.cdp(session, "Input.dispatchKeyEvent", %{
        type: type,
        key: "End",
        code: "End",
        windowsVirtualKeyCode: 35,
        nativeVirtualKeyCode: 35
      })
    end
  end

  # Something 3,000px tall past the foot of the frame's content, taking no room of its own: what
  # ticket 107's clip is there for. Nothing on these pages overflows it now, so without this a clip
  # turned back into a scroller would change nothing a test could see. Answers whether it overflows,
  # and where the frame's scroller is after being sent to its end.
  @overflow_frame """
  const content = document.querySelector('#frame-content')
  const box = document.createElement('div')
  box.style.cssText = 'height: 0; flex-shrink: 0'
  box.innerHTML = '<div style="height: 3000px"></div>'
  content.append(box)
  content.scrollTop = 99999
  return {overflows: content.scrollHeight > content.clientHeight + 1000, top: content.scrollTop}
  """

  # The frame's scroller made one a wheel can move, so that the column's end has something to hand
  # the wheel on to: the column is contained, and hands it nothing.
  @scrollable_frame """
  const content = document.querySelector('#frame-content')
  content.style.overflowY = 'auto'
  return {aside: document.querySelector('#frame-aside').scrollTop, top: content.scrollTop}
  """

  # What the document beside a chat step does when it is longer than the window. Ticket 107 clipped
  # `#frame-content` so that the dock stays at the foot, and with it the column had nothing that
  # scrolled it: everything under the fold was cut off. The column scrolls in itself (`.frame-aside`
  # on a fill page), and nothing else moves. Seen failing without the rule: the column does not move
  # and the last line stays about 7,300px down a window of 857. With `#frame-content` scrolling in
  # the column's place, it carries the dock off the screen, and the dock assertions fail.
  # `clip` turned to `auto` with the column's rule kept changes nothing a person sees today, and the
  # test above (375px) passes with it: the assertions on a made overflow are what hold it. Nothing
  # else on these pages scrolls at the column's end today either, so `overscroll-behavior` is held
  # by the last step, on a frame made to scroll.
  # The step's Talk has a conversation to leave where it is; the ticket's page opens on Steps.
  for {path, conversation} <- [long_step: "messages-pane", long_step_ticket: nil],
      how <- [:wheel, :keys] do
    @tag conversation: conversation
    test "the document beside a step scrolls in a column of its own and moves nothing else (#{path}, #{how})",
         %{token: token, conversation: conversation} do
      look(Setups.Chats.build(), token, [
        "width wide",
        "visit :#{unquote(path)}",
        ~s|wait "#aside-document p"|,
        fn session ->
          before = placed(session, @docked)
          before_state = aside_state(session)
          assert before_state["aside"] == 0
          # Nothing of it is in reach yet: the premise of the test.
          assert before_state["lastBottom"] > before_state["window"] * 2

          if conversation,
            do:
              assert(
                Enum.any?(before_state["middle"], &match?([^conversation, _], &1)),
                inspect(before_state)
              )

          scroll_aside(session, unquote(how))

          after_state = aside_state(session)
          where = inspect({before_state, after_state, before, placed(session, @docked)})
          # Nothing docked has moved, nor the frame's scroller, nor the conversation's.
          assert placed(session, @docked) == before, where
          assert after_state["frame"] == 0, where
          assert after_state["middle"] == before_state["middle"], where
          # And the document's end is in view, by the column's own scrolling.
          assert after_state["lastText"] =~ "The very last line", where
          assert after_state["aside"] > 0, where
          assert after_state["lastBottom"] <= after_state["window"], where
        end,
        fn session ->
          before = placed(session, @docked)

          %{"overflows" => overflows, "top" => top} =
            Look.script(session, "return (function () { #{@overflow_frame} })()")

          assert overflows
          assert top == 0
          assert placed(session, @docked) == before
        end,
        fn session ->
          %{"aside" => at_end, "top" => 0} =
            Look.script(session, "return (function () { #{@scrollable_frame} })()")

          assert at_end > 0
          wheel(session, 900)
          # Back up again: once this has moved the column, the wheel down before it has been dealt
          # with too.
          wheel(session, -300)

          Device.until(
            session,
            "return document.querySelector('#frame-aside').scrollTop < #{at_end}" <>
              " || document.querySelector('#frame-content').scrollTop > 0",
            "the wheel up over the column"
          )

          assert aside_state(session)["frame"] == 0
        end
      ])
    end
  end

  # The same column on a project chat, *What it changed*, on a window too short for it.
  test "a chat's changes column is reached to its end on a short wide window", %{token: token} do
    end_of_column = """
    const e = document.querySelector('#chat-aside-branch')
    return {bottom: e.getBoundingClientRect().bottom, window: innerHeight}
    """

    look(Setups.Chats.build(), token, [
      fn session -> size(session, {1600, 420}) end,
      "visit :responding",
      ~s|wait "#chat-aside-branch"|,
      fn session ->
        before = placed(session, @docked)
        %{"bottom" => bottom, "window" => window} = Look.script(session, end_of_column)
        assert bottom > window

        scroll_aside(session, :wheel)

        %{"bottom" => bottom, "window" => window} = Look.script(session, end_of_column)
        assert bottom <= window
        assert placed(session, @docked) == before
        assert aside_state(session)["frame"] == 0
      end
    ])
  end

  # Where the open patch's file name is against the column's top, what is drawn just under that
  # top, and whether the patch runs on above and below the column.
  @patch_name """
  const aside = document.querySelector('#frame-aside').getBoundingClientRect()
  const name = document.querySelector('#aside-files .diff-details[open] > summary')
  const patch = name.parentElement.getBoundingClientRect()
  const r = name.getBoundingClientRect()
  const hit = document.elementFromPoint(r.left + r.width / 2, aside.top + 3)
  return {
    gap: r.top - aside.top,
    atTop: name.contains(hit) ? 'the name' : hit.className,
    through: patch.top < aside.top && patch.bottom > aside.bottom
  }
  """

  # The name sticks to the top of whatever scrolls the patch (UX pass, B3), and a sticky box holds
  # below its scroller's top padding: with the column the scroller and the padding its own, the name
  # stopped 24px down and lines of code ran through the gap above it (ticket 129's review).
  test "an open patch keeps its file's name at the top of a chat's column", %{token: token} do
    look(Setups.Chats.build(), token, [
      "width wide",
      "visit :long_patch",
      ~s|click "#aside-files summary"|,
      ~s|wait "#aside-files .diff-patch"|,
      fn session ->
        # Put there, and not wheeled: where the column is is what is asked, not how it got there.
        Look.script(
          session,
          "document.querySelector('#frame-aside').scrollTop = 800; return true"
        )

        Device.until(
          session,
          "return document.querySelector('#frame-aside').scrollTop >= 800",
          "the column 800px down its patch"
        )

        state = Look.script(session, "return (function () { #{@patch_name} })()")
        assert state["through"], inspect(state)
        assert abs(state["gap"]) < 1, inspect(state)
        assert state["atTop"] == "the name", inspect(state)
      end
    ])
  end

  # Criterion 3: the bar fits a 360px phone with no label cut: each button holds its words (nothing
  # overflows it, in either direction), and the row stays inside the window.
  @bar_fit """
  return [...document.querySelectorAll('#way-bar .ui-btn')].map(b => {
    const r = b.getBoundingClientRect()
    return {id: b.id, text: b.textContent.trim(), cutX: b.scrollWidth > b.clientWidth + 1, cutY: b.scrollHeight > b.clientHeight + 1, right: r.right, left: r.left}
  })
  """

  test "the way forward's bar holds its words at 360px: with Talk beside it, and with a long label",
       %{token: token} do
    look(Setups.Decision.build(), token, [
      fn session -> size(session, {360, 640}) end,
      "visit :step_ticket",
      ~s|wait "#way-bar"|,
      fn session -> bar_fits!(session, "way-talk") end,
      "visit :changeset",
      ~s|wait "#way-forward"|,
      fn session -> bar_fits!(session, "way-forward") end
    ])
  end

  defp bar_fits!(session, id) do
    buttons = Look.script(session, "return (function () { #{@bar_fit} })()")
    assert id in Enum.map(buttons, & &1["id"]), inspect(buttons)

    for button <- buttons do
      refute button["cutX"] or button["cutY"], "#{button["text"]} is cut: #{inspect(buttons)}"
      assert button["left"] >= 0 and button["right"] <= 360, inspect(buttons)
    end
  end

  test "a box grown to six lines shows the caret's line, keeps its scroll through an update and stays six lines tall when the keyboard comes",
       %{token: token} do
    look(Setups.Decision.build(), token, [
      fn session -> size(session, @short) end,
      "visit :merge",
      ~s|wait "#draft"|,
      fn session ->
        touch(session)
        field = Wallaby.Browser.find(session, Wallaby.Query.css("#draft"))
        Wallaby.Element.click(field)

        Wallaby.Element.send_keys(
          field,
          Enum.intersperse(~w(one two three four five six seven eight nine ten), :enter)
        )

        Device.until(
          session,
          "const t = document.querySelector('#draft'); return t.scrollHeight > t.clientHeight",
          "the box to scroll"
        )

        six = """
        const t = document.querySelector('#draft')
        const s = getComputedStyle(t)
        return Math.abs(t.clientHeight + parseFloat(s.borderTopWidth) + parseFloat(s.borderBottomWidth) -
          (parseFloat(s.lineHeight) * 6 + parseFloat(s.paddingTop) + parseFloat(s.paddingBottom))) < 2
        """

        # The caret's line: the box is scrolled to its end.
        assert Look.script(session, """
               const t = document.querySelector('#draft')
               return t.scrollHeight - t.scrollTop - t.clientHeight < 2
               """)

        assert Look.script(session, six)

        # A measure with the caret elsewhere keeps where the box was scrolled to.
        Look.script(session, """
        const t = document.querySelector('#draft')
        t.setSelectionRange(0, 0)
        t.scrollTop = 12
        t.dispatchEvent(new Event('input', {bubbles: true}))
        """)

        assert Look.script(session, "return document.querySelector('#draft').scrollTop") == 12

        # The keyboard comes: still six lines.
        size(session, @keyboard)

        Device.until(
          session,
          "return !!document.querySelector('#frame[data-keyboard]')",
          "the keyboard"
        )

        # outside: Chromium (the page's own scroll and layout settling after an input event)
        Process.sleep(200)
        assert Look.script(session, six)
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

        # outside: Chromium (the typed lines are scrolled and laid out by the page, with no event to wait for)
        Process.sleep(1_500)

        assert Look.script(session, """
               const box = document.querySelector('textarea').getBoundingClientRect()
               const dock = document.querySelector('#frame-composer').getBoundingClientRect()
               return box.bottom <= dock.top
               """),
               inspect(
                 placed(session, [
                   "#frame",
                   "#frame-top",
                   "#frame-content",
                   ".frame-body",
                   "#frame-composer",
                   "textarea"
                 ])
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
        # Five views with counts, `Tickets 209 · Backlog · …`; four filters, `All 209 · … ·
        # On hold 72`.
        assert length(Wallaby.Browser.all(session, Wallaby.Query.css(".ui-strip-tab"))) == 5
        assert spilled(session, ".ui-strip-tab") == []
        assert spilled(session, ".project-section-head .ui-seg-opt") == []
      end
    ])
  end

  test "a ruleset's ↑, ↓ and × are each 46px tall and stay on the line of a long rule's name",
       %{token: token} do
    look(Setups.CredentialRules.build(), token, [
      fn session -> size(session, @short) end,
      "visit :long_ruleset",
      ~s|wait "#ruleset-rules .rules-row"|,
      fn session ->
        # Three rules, the first two with a 55- and a 100-character name: every control of every
        # entry is as tall as a finger and sits on one line with its name.
        shape =
          Look.script(session, """
          return Array.from(document.querySelectorAll('#ruleset-rules .rules-row')).map(row => {
            const top = row.getBoundingClientRect().top
            return Array.from(row.querySelectorAll('.rules-move')).map(b => {
              const r = b.getBoundingClientRect()
              return [Math.round(r.height), Math.abs(r.top - top) < 40, r.right <= innerWidth]
            })
          })
          """)

        assert length(shape) == 3

        for controls <- shape, [height, on_the_line, inside] <- controls do
          assert height >= 46
          assert on_the_line
          assert inside
        end

        assert spilled(session, ".rules-sentence") == []
        assert Look.script(session, "return document.documentElement.scrollWidth <= innerWidth")
      end
    ])
  end

  test "the days and the projects of a rule are each a finger's target, 44px both ways for a day",
       %{token: token} do
    look(Setups.CredentialRules.build(), token, [
      fn session -> size(session, @short) end,
      "visit :days_rule",
      ~s|wait "#rule-days label"|,
      fn session ->
        targets =
          Look.script(session, """
          return Array.from(document.querySelectorAll('#rule-days label')).map(l => {
            const r = l.getBoundingClientRect()
            return [Math.round(r.width), Math.round(r.height), r.left >= 0 && r.right <= innerWidth]
          })
          """)

        assert length(targets) == 7

        for [width, height, inside] <- targets do
          assert width >= 44
          assert height >= 44
          assert inside
        end

        assert Look.script(session, "return document.documentElement.scrollWidth <= innerWidth")
      end,
      "visit :project_rule",
      ~s|wait "#rule-project .rules-toggle"|,
      fn session ->
        targets =
          Look.script(session, """
          return Array.from(document.querySelectorAll('#rule-project .rules-toggle')).map(l => {
            const r = l.getBoundingClientRect()
            return [Math.round(r.height), r.left >= 0 && r.right <= innerWidth]
          })
          """)

        assert targets != []

        for [height, inside] <- targets do
          assert height >= 44
          assert inside
        end

        assert Look.script(session, "return document.documentElement.scrollWidth <= innerWidth")
      end
    ])
  end

  # A swap's two lines (`docs/design/ui.md` § Talk): the line where the work went on, and the now
  # line while the credential is asked for. Each is a sentence on a phone, and neither is cut off or
  # pushes the page sideways.
  test "the words of a swap fit a phone's width", %{token: token} do
    fits = """
    const has = (e) => e.textContent.includes(arguments[1])
    const e = [...document.querySelectorAll(arguments[0])].find(e => has(e) && ![...e.children].some(has))
    if (!e) return 'missing'
    const r = e.getBoundingClientRect()
    return r.left >= 0 && r.right <= innerWidth && e.scrollWidth <= e.clientWidth + 1 &&
      document.documentElement.scrollWidth <= innerWidth ? 'fits' : 'does not fit'
    """

    look(Setups.Chats.build(), token, [
      fn session -> size(session, @short) end,
      "visit :swapped",
      ~s|wait ".chat-continued"|,
      fn session ->
        assert swap_words(session, fits, ".chat-continued span", "continued on") == "fits"
      end,
      "visit :switching",
      ~s|wait text "switching credential"|,
      fn session ->
        assert swap_words(session, fits, "span, p, div", "switching credential") == "fits"
      end
    ])
  end

  # The marks (`docs/design/ui.md` § Marks, ticket 107): the running mark is a dot that pulses only
  # while something runs and not at all under reduced motion, and a warning word leads with an icon
  # drawn by the stylesheet, never a glyph in the text.
  test "the running dot pulses and stops under reduced motion, and a warning word leads with the icon",
       %{token: token} do
    look(Setups.Chats.build(), token, [
      fn session -> size(session, @short) end,
      "visit :switching",
      ~s|wait text "switching credential"|,
      fn session ->
        dot =
          "return getComputedStyle(document.querySelector('.ui-run-dot[data-running]')).animationName"

        assert Look.script(session, dot) == "ui-run-pulse"

        Device.cdp(session, "Emulation.setEmulatedMedia", %{
          features: [%{name: "prefers-reduced-motion", value: "reduce"}]
        })

        assert Look.script(session, dot) == "none"

        # The icon is a mask on the word's `::before`; it is drawn in the word's own colour.
        icon = """
        const w = document.querySelector('#now-line .text-warning')
        const s = getComputedStyle(w, '::before')
        return [s.content, s.maskImage.startsWith('url("data:image/svg+xml'), s.backgroundColor === getComputedStyle(w).color]
        """

        assert Look.script(session, icon) == ["\"\"", true, true]
        refute Look.script(session, "return document.body.textContent.includes('△')")
      end
    ])
  end

  # Later's menu (`docs/design/ui.md` § Snoozing, ticket 106) opens above its button and may be taller
  # than what is left of a short phone: every row, with *Pick a time…* open and its field and
  # Snooze under it, has to be where a finger lands after the menu is scrolled to it. Once on the
  # queue's dock and once in the card of questions, whose own form the menu's rows are outside of.
  @menu_reach """
  const menu = document.querySelector('#queue-later-menu')
  if (!menu) return 'no menu'
  const box = menu.getBoundingClientRect()
  const rows = []
  const controls = menu.querySelectorAll('.snooze-row, .snooze-field, .snooze-pick button')
  for (const row of controls) {
    if (row.hidden || row.offsetParent === null) continue
    row.scrollIntoView({block: 'nearest'})
    const b = row.getBoundingClientRect()
    const hit = document.elementFromPoint(b.left + b.width / 2, b.top + b.height / 2)
    rows.push([row.textContent.trim().slice(0, 24) || row.className, row === hit || row.contains(hit)])
  }
  return {inside: box.top >= 0 && box.bottom <= innerHeight && box.left >= 0 && box.right <= innerWidth,
          rows: rows}
  """

  test "every row of Later's menu is reachable on a short phone, with Pick a time open", %{
    token: token
  } do
    reach = fn session ->
      seen = Look.script(session, @menu_reach)
      assert seen["inside"], "the menu is off the screen: #{inspect(seen)}"
      # Skip, five times, Pick a time, the field and Snooze.
      assert length(seen["rows"]) >= 8
      assert Enum.all?(seen["rows"], fn [_name, hit] -> hit end), inspect(seen["rows"])
    end

    look(Setups.Snooze.build(), token, [
      fn session -> size(session, @short) end,
      "visit :approval",
      ~s|wait "#queue-later"|,
      &settle/1,
      ~s|click "#queue-later"|,
      ~s|wait "#queue-later-menu"|,
      &settle/1,
      ~s|click "#queue-later-menu button[aria-expanded]"|,
      ~s|wait "#queue-later-at"|,
      reach,
      "visit :questions",
      ~s|wait "#queue-later"|,
      &settle/1,
      ~s|click "#queue-later"|,
      ~s|wait "#queue-later-menu"|,
      &settle/1,
      ~s|click "#queue-later-menu button[aria-expanded]"|,
      ~s|wait "#queue-later-at"|,
      reach
    ])
  end

  # The grant sheet (`docs/design/ui.md` § Access, ticket 109) is long — reach, seven areas, five rows of
  # git — and its **Grant** is in a foot that stays in sight: under no other element and inside the
  # window at an iPhone SE's height, and still when the keyboard has taken half of it.
  test "the grant sheet's Grant stays in reach on a short phone and with the keyboard up", %{
    token: token
  } do
    reachable = fn session ->
      assert tappable(session, "#grant-take") == "tappable",
             inspect(placed(session, ["#grant-take", "#grant-sheet", ".way-foot"]))

      [[_top, bottom, left, right]] = placed(session, ["#grant-take"])["#grant-take"]
      window = Look.script(session, "return [innerHeight, innerWidth]")
      assert bottom <= hd(window)
      assert left >= 0 and right <= List.last(window)
    end

    look(Setups.Access.build(), token, [
      fn session -> size(session, @short) end,
      "visit :queue",
      ~s|wait "#access-review"|,
      &settle/1,
      ~s|click "#access-review"|,
      ~s|wait "#grant-take"|,
      reachable,
      fn session -> size(session, @keyboard) end,
      reachable
    ])
  end

  # The archived notice and its Unpack dialog (`docs/design/ui.md` § Dialogs, ticket 114): the notice
  # never runs past a phone's edge, and the dialog is a box wholly inside the window, whatever its
  # height, with both its buttons under a finger and 44px tall.
  test "the archived notice fits a phone and its Unpack dialog is wholly in reach", %{
    token: token
  } do
    dialog = "#ticket-archive-dialog"

    inside = fn session ->
      [[top, bottom, left, right]] = placed(session, [dialog])[dialog]

      [height, width, scroll] =
        Look.script(
          session,
          "return [innerHeight, innerWidth, document.documentElement.scrollWidth]"
        )

      assert top >= 0 and bottom <= height and left >= 0 and right <= width,
             inspect(placed(session, [dialog]))

      assert scroll <= width
    end

    finger = fn session, css ->
      assert tappable(session, css) == "tappable", inspect(placed(session, [css]))
      [[top, bottom, _left, _right]] = placed(session, [css])[css]
      assert bottom - top >= 44, "#{css} is #{bottom - top}px tall"
    end

    for window <- [@short, {412, 915}] do
      look(Setups.Archive.build(), token, [
        fn session -> size(session, window) end,
        "visit :ticket",
        ~s|wait "#ticket-archive"|,
        fn session ->
          [width, scroll] =
            Look.script(session, "return [innerWidth, document.documentElement.scrollWidth]")

          assert scroll <= width
        end,
        &settle/1,
        ~s|click "#ticket-archive-unpack"|,
        ~s|wait "#ticket-archive-dialog[open]"|,
        inside,
        fn session -> finger.(session, "#ticket-archive-dialog-go") end,
        fn session -> finger.(session, "#ticket-archive-dialog-keep") end
      ])
    end
  end

  # Ticket 116 (`docs/design/ui.md` § Usage, § Account settings): a card per credential on Usage is one
  # to a row at 360px, a name with markup and no end is cut to its card, and a row's Custom weights
  # on You fit beside their Save without pushing the page sideways.
  test "the credential cards fit 360px, one to a row, and the Custom weights fit their row",
       %{token: token} do
    page_fits = fn session ->
      [width, scroll] =
        Look.script(session, "return [innerWidth, document.documentElement.scrollWidth]")

      assert scroll <= width, "the page is #{scroll}px wide in a #{width}px window"
    end

    look(Setups.UsageCredentials.build(), token, [
      fn session -> size(session, {360, 640}) end,
      "visit :usage",
      ~s|wait ".cc"|,
      page_fits,
      fn session ->
        cards = placed(session, [".cc"])[".cc"]
        assert length(cards) == 6, inspect(cards)

        # One to a row: the same left and right edge, each below the one before, inside the window.
        edges = Enum.map(cards, fn [_top, _bottom, left, right] -> {left, right} end)
        assert length(Enum.uniq(edges)) == 1, inspect(cards)
        assert Enum.all?(edges, fn {left, right} -> left >= 0 and right <= 360 end)

        tops = Enum.map(cards, &hd/1)
        assert tops == Enum.sort(Enum.uniq(tops)), inspect(cards)

        # A name that has no end stops at its card's edge.
        names = placed(session, [".cc-name"])[".cc-name"]

        stops =
          Enum.zip_with(names, cards, fn [_t, _b, _l, name], [_t2, _b2, _l2, card] ->
            name <= card
          end)

        assert Enum.all?(stops), inspect({names, cards})
      end,
      "visit :settings",
      ~s|wait "form[id^=plan-] select"|,
      page_fits,
      fn session ->
        Look.script(session, """
        const select = document.querySelector('form[id^=plan-] select')
        select.value = 'custom'
        select.dispatchEvent(new Event('input', {bubbles: true}))
        select.dispatchEvent(new Event('change', {bubbles: true}))
        return true
        """)
      end,
      ~s|wait ".you-plan-custom"|,
      page_fits,
      fn session ->
        boxes = placed(session, [".you-plan-boxes input", ".you-plan-custom button"])

        controls = boxes[".you-plan-boxes input"] ++ boxes[".you-plan-custom button"]

        for [_top, _bottom, left, right] <- controls do
          assert left >= 0 and right <= 360, inspect(boxes)
        end

        # Under a finger is asked of what is on screen: bring the Save into the window first.
        Look.script(
          session,
          "document.querySelector('.you-plan-custom button').scrollIntoView({block: 'center'}); return true"
        )

        assert tappable(session, ".you-plan-custom button") == "tappable", inspect(boxes)
      end
    ])
  end

  # One backlog on a short phone (`docs/design/ui.md` § The backlog page, § The queue): a row's title
  # keeps the width its controls used to take, and a proposal is decided without scrolling.
  test "a backlog row's title has the row's width, and a proposal's Put on hold is in reach on a short phone",
       %{token: token} do
    look(Setups.Sorting.build(), token, [
      fn session -> size(session, @short) end,
      "visit :backlog",
      ~s|wait ".ms-title"|,
      &assert_titles_wide/1,
      fn session -> size(session, {768, 1024}) end,
      &assert_titles_wide/1,
      fn session -> size(session, {1440, 900}) end,
      &assert_titles_wide/1,
      fn session -> size(session, @short) end,
      "visit :queue",
      ~s|wait "#queue-proposal-admit-face"|,
      &settle/1,
      fn session ->
        assert tappable(session, "#queue-proposal-admit-face") == "tappable",
               inspect(placed(session, ["#queue-proposal-admit-face", "#queue-proposal-form"]))

        assert tappable(session, "#queue-proposal-decline") == "tappable"
      end
    ])
  end

  # No row's controls narrow its title to a sliver: the desktop column that left one letter a line.
  defp assert_titles_wide(session) do
    [width, scroll] =
      Look.script(session, "return [innerWidth, document.documentElement.scrollWidth]")

    titles = placed(session, [".ms-title"])[".ms-title"]
    assert titles != []

    for [_top, _bottom, left, right] <- titles do
      assert right <= width, inspect({width, titles})
      assert right - left >= 180, inspect({width, titles})
    end

    assert scroll <= width, "the page is #{scroll}px wide in a #{width}px window"
  end

  # The moved-button guard ignores a press on a button that moved in the last half second
  # (`assets/js/moved_guard.js`), and a page that has just loaded has moved some.
  defp settle(_session) do
    # outside: Chromium (the guard's half second, which the page runs on its own clock)
    Process.sleep(700)
  end

  defp swap_words(session, fits, css, text),
    do: Look.script(session, "return (function () { #{fits} })('#{css}', '#{text}')")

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

  # How the next attempt begins (`docs/design/ui.md` § How a return starts, ticket 119): the four
  # words of Run again's switch are one row inside a phone's width, each a finger's target, and the
  # line under them wraps within it.
  test "the switch for how an attempt begins fits 375px, its four words each a finger's target",
       %{token: token} do
    look(Setups.ReturnStart.build(), token, [
      fn session -> size(session, @short) end,
      "visit :large",
      ~s|wait "#way-other"|,
      "click #way-other",
      ~s|wait "#way-start-switch"|,
      "click label[for=way-pick-again]",
      ~s|wait "#way-again-fields"|,
      fn session ->
        words =
          placed(session, ["#way-start-switch .ui-seg-opt"])["#way-start-switch .ui-seg-opt"]

        assert length(words) == 4, inspect(words)

        # One row, in order, inside the window, each at least a finger tall.
        assert words |> Enum.map(&Enum.at(&1, 0)) |> Enum.uniq() |> length() == 1, inspect(words)
        lefts = Enum.map(words, &Enum.at(&1, 2))
        assert lefts == Enum.sort(lefts), inspect(words)

        for [top, bottom, left, right] <- words do
          assert left >= 0 and right <= 375, inspect(words)
          assert bottom - top >= 32, inspect(words)
        end

        [width, scroll] =
          Look.script(session, "return [innerWidth, document.documentElement.scrollWidth]")

        assert scroll <= width, "the page is #{scroll}px wide in a #{width}px window"

        [says] = placed(session, ["#way-start-says"])["#way-start-says"]
        assert Enum.at(says, 2) >= 0 and Enum.at(says, 3) <= 375, inspect(says)

        # The switch sits below the first screen (the label and the form's other fields are above
        # it), where the foot bar is drawn over it until a finger scrolls it up: a person does, so
        # the press is asked of the switch once it is in the middle of the window.
        Look.script(
          session,
          "document.querySelector('#way-start-switch').scrollIntoView({block: 'center'}); return 1"
        )

        assert tappable(session, "#way-start-switch .ui-seg-opt") == "tappable"
      end
    ])
  end
end
