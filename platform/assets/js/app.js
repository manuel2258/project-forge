// If you want to use Phoenix channels, run `mix help phx.gen.channel`
// to get started and then uncomment the line below.
// import "./user_socket.js"

// You can include dependencies in two ways.
//
// The simplest option is to put them in assets/vendor and
// import them using relative paths:
//
//     import "../vendor/some-package.js"
//
// Alternatively, you can `npm install some-package --prefix assets` and import
// them using a path starting with the package name:
//
//     import "some-package"
//
// If you have dependencies that try to import CSS, esbuild will generate a separate `app.css` file.
// To load it, simply add a second `<link>` to your `root.html.heex` file.

// Include phoenix_html to handle method=PUT/DELETE in forms and buttons.
import "phoenix_html"
// Establish Phoenix Socket and LiveView configuration.
import {Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"
import {hooks as colocatedHooks} from "phoenix-colocated/forge"
import topbar from "../vendor/topbar"
import {PushSubscribe, registerServiceWorker} from "./push"
import {Connection, listen, reconnectAfterMs, rejoinAfterMs} from "./connection"
import {guard} from "./moved_guard"
import {PageFrame} from "./page_frame"
import {keepColour, start as colourCode} from "./code_colour"

const csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content")
// The look a connected render of a ticket's page drew (`ForgeWeb.TicketLive`); none elsewhere.
const ticketLook = () => {
  const el = document.getElementById("ticket-look")
  return el ? {look: {ticket: el.dataset.ticket, since: el.dataset.since || ""}} : {}
}

// How far back each stream a page holds was read (`ForgeWeb.JobStream.reach_of/1`, drawn as
// `#stream-reach`), so that a rejoin reads it back as far — in one query — and not the newest page
// alone (`docs/design/ui.md` § A reconnect is not a reload). The server takes a position only when
// it is a whole number of the page's own job.
const streamReach = () => {
  const el = document.getElementById("stream-reach")
  if (!el) return {}
  const reach = {}
  for (const [key, value] of Object.entries(el.dataset)) if (value) reach[key] = value
  return Object.keys(reach).length ? {reach} : {}
}

// A page that read back to a row (the job page's failure link) asks for it to be scrolled to.
window.addEventListener("phx:scroll-to", ({detail}) => {
  document.getElementById(detail.id)?.scrollIntoView({block: "start"})
})

const liveSocket = new LiveSocket("/live", Socket, {
  longPollFallbackMs: 2500,
  // Asked again at every join. A rejoin of a ticket's page sends back the look the page was
  // opened with, so the rejoin records none (`docs/design/ui.md` § The end of the pass, and
  // *All*).
  params: () => ({_csrf_token: csrfToken, ...ticketLook(), ...streamReach()}),
  hooks: {...colocatedHooks, PushSubscribe, Connection, PageFrame},
  // Code coloured in the browser keeps its colour through a redraw that did not change its text.
  dom: {onBeforeElUpdated: keepColour},
  // Given rather than Phoenix's own, so the top bar can count down to the next try.
  reconnectAfterMs,
  rejoinAfterMs,
})
listen(liveSocket.socket)

// A button that moved in the last half second ignores a tap.
guard()

// Show progress bar on live navigation and form submits
topbar.config({barColors: {0: "#29d"}, shadowColor: "rgba(0, 0, 0, .3)"})
// Not for a lost connection: the top bar says that itself, and nothing else moves
// (docs/design/ui.md § Connection state).
window.addEventListener("phx:page-loading-start", info => {
  if (info.detail?.kind !== "error") topbar.show(300)
})
window.addEventListener("phx:page-loading-stop", _info => topbar.hide())

// The stepper's − and + (ForgeWeb.UI.Forms.stepper/1): step the number in the browser, within
// its min and max, and fire `input` so the form's phx-change runs as if it had been typed.
window.addEventListener("forge:step", event => {
  const input = event.target
  if (event.detail.by > 0) input.stepUp(); else input.stepDown()
  input.dispatchEvent(new Event("input", {bubbles: true}))
})

// connect if there are any LiveViews on the page
liveSocket.connect()
registerServiceWorker()

// Code on the page is coloured in the browser, near the screen (assets/js/code_colour.js). After the
// connect, and never able to stop it: colour only adds to a page, so a failure here is a page without
// colour and not a page that never joined.
try {
  colourCode()
} catch (error) {
  console.warn("code colour did not start", error)
}

// expose liveSocket on window for web console debug logs and latency simulation:
// >> liveSocket.enableDebug()
// >> liveSocket.enableLatencySim(1000)  // enabled for duration of browser session
// >> liveSocket.disableLatencySim()
window.liveSocket = liveSocket

// The lines below enable quality of life phoenix_live_reload
// development features:
//
//     1. stream server logs to the browser console
//     2. click on elements to jump to their definitions in your code editor
//
if (process.env.NODE_ENV === "development") {
  window.addEventListener("phx:live_reload:attached", ({detail: reloader}) => {
    // Enable server log streaming to client.
    // Disable with reloader.disableServerLogs()
    reloader.enableServerLogs()

    // Open configured PLUG_EDITOR at file:line of the clicked element's HEEx component
    //
    //   * click with "c" key pressed to open at caller location
    //   * click with "d" key pressed to open at function component definition location
    let keyDown
    window.addEventListener("keydown", e => keyDown = e.key)
    window.addEventListener("keyup", _e => keyDown = null)
    window.addEventListener("click", e => {
      if(keyDown === "c"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtCaller(e.target)
      } else if(keyDown === "d"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtDef(e.target)
      }
    }, true)

    window.liveReloader = reloader
  })
}

