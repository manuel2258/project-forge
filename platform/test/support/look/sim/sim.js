// The simulation page's script (docs/design/look.md § Simulating a change). Every
// `<section class="sim-option">` holds a `<template>` with a screen's markup — the frame as
// `bin/look`'s `html` step saved it, then changed — and is drawn in frames of the real sizes, on
// the platform's own stylesheet, so the layout's media queries and `100dvh` answer to the frame
// as they would to a phone. A section with `data-option` can be chosen; its id is what the store
// keeps under `choice`, with a comment per option under `comment:<id>` and an overall one under
// `comment`. Read it live from `$FORGE_PAGES_URL`, or as the ticket's document `<page>@data.json`.
(function () {
  const SIZES = {
    phone: { w: 412, h: 915, label: "Phone 412×915" },
    short: { w: 375, h: 667, label: "Short phone 375×667" },
    keyboard: { w: 412, h: 442, label: "Keyboard up 412×442" },
    portrait: { w: 1080, h: 1500, label: "Portrait 1080×1500" },
    wide: { w: 1600, h: 1000, label: "Wide 1600×1000" }
  }
  const store = window.forge
  let size = "phone"
  // The app sets `data-theme` on <html> before its first paint and the stylesheet's own default,
  // with none, is dark: a screen is drawn in the theme chosen here, light first.
  let theme = "light"

  // The screen in a document of its own, on the stylesheet beside this page: a `srcdoc` frame
  // inherits the page's sandbox and resolves `forge.css` against it.
  const screen = (markup) =>
    `<!doctype html><html lang="en" data-theme="${theme}"><head><meta charset="utf-8">` +
    '<meta name="viewport" content="width=device-width, initial-scale=1">' +
    '<link rel="stylesheet" href="forge.css"></head>' +
    '<body class="bg-bg text-ink">' + markup + "</body></html>"

  function draw() {
    const s = SIZES[size]
    document.querySelectorAll(".sim-option").forEach((section) => {
      const tpl = section.querySelector("template")
      let box = section.querySelector(".sim-screen")
      if (!tpl) return
      if (!box) {
        box = document.createElement("div")
        box.className = "sim-screen"
        box.appendChild(document.createElement("iframe"))
        tpl.after(box)
      }
      const frame = box.querySelector("iframe")
      const scale = Math.min(1, (section.clientWidth - 2) / s.w)
      frame.width = s.w
      frame.height = s.h
      frame.style.transform = `scale(${scale})`
      box.style.width = `${Math.round(s.w * scale)}px`
      box.style.height = `${Math.round(s.h * scale)}px`
      const doc = screen(tpl.innerHTML)
      if (frame.srcdoc !== doc) frame.srcdoc = doc
    })
    document.querySelectorAll(".sim-sizes button").forEach((b) =>
      b.setAttribute("aria-pressed", b.dataset.size === size || b.dataset.theme === theme))
  }

  function controls() {
    const bar = document.createElement("div")
    bar.className = "sim-sizes"
    for (const [key, s] of Object.entries(SIZES)) {
      const b = document.createElement("button")
      b.type = "button"
      b.dataset.size = key
      b.textContent = s.label
      b.addEventListener("click", () => { size = key; draw() })
      bar.appendChild(b)
    }
    for (const key of ["light", "dark"]) {
      const b = document.createElement("button")
      b.type = "button"
      b.dataset.theme = key
      b.textContent = key === "light" ? "Light" : "Dark"
      b.addEventListener("click", () => { theme = key; draw() })
      bar.appendChild(b)
    }
    document.querySelector(".sim-head")?.after(bar)

    document.querySelectorAll(".sim-option[data-option]").forEach((section) => {
      const id = section.dataset.option
      const foot = document.createElement("div")
      foot.className = "sim-foot"
      foot.innerHTML =
        '<button type="button" class="sim-choose">Choose this</button>' +
        '<textarea class="sim-note" rows="2" placeholder="What would you change about this one?"></textarea>'
      section.appendChild(foot)
      foot.querySelector(".sim-choose").addEventListener("click", () => { store && store.set("choice", id); mark(id) })
      foot.querySelector(".sim-note").addEventListener("input", (e) => { store && store.set("comment:" + id, e.target.value) })
    })

    const overall = document.querySelector(".sim-comment")
    if (overall) overall.addEventListener("input", (e) => { store && store.set("comment", e.target.value) })
  }

  function mark(choice) {
    document.querySelectorAll(".sim-option[data-option]").forEach((section) => {
      const on = section.dataset.option === choice
      section.toggleAttribute("data-chosen", on)
      section.querySelector(".sim-choose").textContent = on ? "Chosen" : "Choose this"
    })
  }

  // What is in the store already: the choice and the comments, someone else's included.
  function fill(all) {
    mark(all.choice)
    document.querySelectorAll(".sim-option[data-option]").forEach((section) => {
      const note = section.querySelector(".sim-note")
      const value = all["comment:" + section.dataset.option]
      if (typeof value === "string" && document.activeElement !== note) note.value = value
    })
    const overall = document.querySelector(".sim-comment")
    if (overall && typeof all.comment === "string" && document.activeElement !== overall) overall.value = all.comment
  }

  controls()
  draw()
  window.addEventListener("resize", draw)
  if (store) {
    store.ready.then(() => store.all()).then(fill)
    store.onChange(() => store.all().then(fill))
  }
})()
