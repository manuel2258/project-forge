defmodule Forge.Look.SimBrowserTest do
  @moduledoc """
  **Why end to end.** What a simulation page is for — an option drawn on the platform's real
  stylesheet and fonts at a phone's real width — happens in a browser, inside a sandboxed frame
  whose origin is opaque, where a font from another address fails and a `srcdoc` frame inherits
  the page's base. Only Chromium can say whether the screen in it is the screen the app draws.
  """

  use Forge.DataCase, tier: :e2e

  import ExUnit.CaptureIO, only: [with_io: 1]

  @moduletag :browser
  @moduletag timeout: 120_000

  alias Forge.Look
  alias Forge.Look.{Device, Sim, Steps}
  alias Wallaby.{Browser, Query}

  # Its own directory under `priv/static/images`, which the partitions of the suite share; no other
  # test writes here.
  @dir "look-sim-test"

  setup do
    root = Path.join(Application.app_dir(:forge, "priv/static/images"), @dir)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  # One option and today's screen, each the frame's markup as the `html` step would save it.
  @screen ~s|<div id="frame" class="frame"><main class="frame-content">a screen</main></div>|

  test "each option is drawn in a frame of the phone's width on the platform's own stylesheet, fonts and light theme, inside a sandboxed page",
       %{root: root} do
    page = Path.join(root, "page")
    Sim.write!(page)

    File.write!(
      Path.join(page, "index.html"),
      File.read!(Path.join(page, "index.html"))
      |> String.replace("<!-- the frame's markup as bin/look's html step saved it -->", @screen)
      |> String.replace("<!-- the changed markup -->", @screen)
    )

    # As forge hosts a page: in a frame sandboxed to scripts alone, so the page's origin is opaque.
    File.write!(
      Path.join(root, "host.html"),
      ~s|<!doctype html><iframe id="page" sandbox="allow-scripts" src="page/index.html" style="width:500px;height:900px"></iframe>|
    )

    {:ok, [visit]} = Steps.parse("visit /images/#{@dir}/host.html")

    check = fn session ->
      Browser.focus_frame(session, Query.css("#page"))

      Device.until(
        session,
        "return document.querySelectorAll('.sim-screen iframe').length === 2",
        "two screens"
      )

      # Only an option can be chosen; today's screen cannot.
      assert Look.script(session, "return document.querySelectorAll('.sim-choose').length") == 1

      Browser.focus_frame(session, Query.css(".sim-option[data-option=a] iframe"))

      seen =
        Device.async(session, """
        await document.fonts.ready
        await Promise.all([document.fonts.load('15px "Instrument Sans"'), document.fonts.load('12px "JetBrains Mono"')])
        const faces = [...document.fonts].filter(f => /Instrument Sans|JetBrains Mono/.test(f.family))
        return {
          width: window.innerWidth,
          theme: document.documentElement.dataset.theme,
          position: getComputedStyle(document.querySelector('#frame')).position,
          fonts: faces.map(f => f.status)
        }
        """)

      assert seen["width"] == 412
      assert seen["theme"] == "light"
      assert seen["position"] == "fixed"
      assert seen["fonts"] != [] and Enum.all?(seen["fonts"], &(&1 == "loaded"))
      Browser.focus_default_frame(session)
    end

    {result, _printed} =
      with_io(fn ->
        Look.run([visit, %{n: 2, text: "call", op: {:call, check}}],
          base_url: Forge.TestEndpoint.base_url("localhost"),
          wait: 3_000
        )
      end)

    # The actual value on the right, and no message (which drops the operands): a could-not-run
    # is then the machine's (`ForgeTest.Machine`).
    assert :ok == result
  end
end
