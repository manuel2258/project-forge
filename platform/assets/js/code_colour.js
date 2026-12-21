// Colour for the code on the page, in the browser (`ForgeWeb.Code`, `docs/design/ui.md` § Colour in
// the browser). The server draws code plain and says what language it is (`data-code-lang`, a
// grammar id of `ForgeWeb.CodeLanguage`); this finds those blocks, and colours the lines that are on
// or near the screen with Shiki (`assets/js/shiki.js`, loaded the first time it is needed), in pieces
// of 200 lines that carry the grammar's state from one piece to the next.
//
// **Colouring can only add colour.** A language with no grammar, a grammar that does not load, a line
// too long to colour, a script that fails: the code stays as the server drew it — plain, numbered,
// tinted — and the failure is a `console.warn`, never an error (a look fails on a page's errors). A
// run of tokens is applied only when the element's text is still what was tokenised and the runs
// spell it; a row's own line break is tokenised as a break and kept as plain text.
//
// **Four kinds of block**, by `data-code-kind`, each with its own rows:
//   lines   a file or an excerpt: `.code-line`s of `.code-text`, one stream from the first line;
//   patch   a file's patch in Files: `.diff-hunk`s each followed by `.diff-line`s of `.diff-text`; a
//           hunk is coloured on its own, the removed lines as the old file and the rest as the new;
//   stream  the whole-file view: `.code-line`s of the new file by `data-line`, in pieces loaded as the
//           reader scrolls, the grammar's state kept by line number (and asked of the server after a
//           jump, `forge:code-context`); the lines it puts back (`data-old`) are coloured in runs;
//   fence   a fenced block of a document: `pre > code`, coloured whole.
//
// A coloured element carries `data-coloured`; the page's patch (`liveSocket`'s `dom`, `keepColour`)
// keeps the colour of an element whose text did not change, so a redraw never leaves coloured code
// plain or coloured code with the wrong lines. A line whose text did change is coloured again, and a
// block whose `data-code-lang` changes is a new block (another file in the same element).

const CHUNK = 200
const MAX_LINE = 2000
const NEAR = "800px 0px"
// How many lines before a piece are tokenised only to learn the grammar's state there.
const LOOKBACK = 2000
const LOOKBACK_BYTES = 256 * 1024
const LANGS = "/shiki/langs"

const blocks = new Map()
const watched = new WeakSet()
let observer = null
let loading = null
let queue = new Set()
let scheduled = false

const warn = (what, error) => console.warn(`forge: code was not coloured: ${what}`, error || "")

// -- loading the highlighter ------------------------------------------------------------------

const highlighter = () => {
  loading ||= new Promise((resolve, reject) => {
    if (window.ForgeShiki) return resolve(window.ForgeShiki)
    const src = document.body.dataset.shikiSrc
    if (!src) return reject(new Error("no script to colour with"))
    const script = document.createElement("script")
    script.src = src
    script.onload = () => (window.ForgeShiki ? resolve(window.ForgeShiki) : reject(new Error("no highlighter")))
    script.onerror = () => reject(new Error(`${src} did not load`))
    document.head.appendChild(script)
  }).catch((error) => {
    warn("the highlighter did not load", error)
    return null
  })
  return loading
}

// A block's language name, once its grammar has loaded; null for none, remembered.
const language = (block) => {
  block.language ||= highlighter().then((shiki) => (shiki ? shiki.load(block.lang, LANGS) : null))
  return block.language
}

// -- applying tokens ----------------------------------------------------------------------------

// Replaces an element's children with the tokens' runs, when its text is what was tokenised and the
// runs spell it: what is drawn is the runs' text, so that is what is compared (the colourer once gave a
// row another line's runs, `docs/design/ui.md` § Colour in the browser). Equivalent mutant
// while `tokenize` is right: it keeps one entry for each string whatever breaks it holds, so no run
// fails the second test, and the test is here so that a wrong entry is never drawn if it ever is not.
const apply = (el, text, tokens) => {
  if (el.textContent !== text) return false
  if (tokens.map(([content]) => content).join("") !== text) return false
  const plain = tokens.every(([, cls, bold, italic]) => !cls && !bold && !italic)
  if (!plain) {
    const nodes = []
    for (const [content, cls, bold, italic] of tokens) {
      if (!content) continue
      if (!cls && !bold && !italic) {
        nodes.push(document.createTextNode(content))
      } else {
        const span = document.createElement("span")
        span.className = [cls, bold && "syn-b", italic && "syn-i"].filter(Boolean).join(" ")
        span.textContent = content
        nodes.push(span)
      }
    }
    el.replaceChildren(...nodes)
  }
  el.setAttribute("data-coloured", "")
  return true
}

const textOf = (el) => el.textContent

// Colours `els` (each a line of text) as one piece from `state`: the state after the last line.
const paint = async (shiki, name, els, state) => {
  const texts = els.map(textOf)
  const {lines, state: after} = await shiki.tokenize(name, texts, state, MAX_LINE)
  els.forEach((el, i) => lines[i] && apply(el, texts[i], lines[i]))
  return after
}

// The state after `texts`, nothing drawn.
const stateAfter = async (shiki, name, texts, state) => {
  if (!texts.length) return state
  return (await shiki.tokenize(name, texts, state, MAX_LINE)).state
}

const uncoloured = (el) => !el.hasAttribute("data-coloured")

// -- finding blocks -----------------------------------------------------------------------------

const kindOf = (el) => el.dataset.codeKind || (el.matches("code") ? "fence" : null)

const rowsOf = (block) => {
  const el = block.el
  switch (block.kind) {
    case "lines": return [...el.querySelectorAll(":scope > .code-line")]
    case "stream": return [...el.querySelectorAll(":scope > .code-line")]
    case "patch": return [...el.querySelectorAll(":scope > .diff-hunk, :scope > .diff-line")]
    default: return [el]
  }
}

// The element of a row that holds its text.
const textEl = (row) => row.querySelector(":scope > .code-text, :scope > .diff-text") || row

// A block is an element and what it says it holds *now*: the repository page opens another file
// into the same element, and the whole-file view of the presentation follows another path, so the
// language is read again each time the element is seen. A language that changed throws away the
// grammar, the states and the colour of the old one.
const register = (el) => {
  const lang = el.dataset.codeLang
  const kind = kindOf(el)
  let block = blocks.get(el)
  if (!lang || !kind) {
    blocks.delete(el)
    return
  }
  if (!block) {
    block = {el, lang, kind, language: null, states: new Map()}
    blocks.set(el, block)
  } else if (block.lang !== lang) {
    Object.assign(block, {lang, language: null, states: new Map()})
    for (const row of rowsOf(block)) {
      const text = textEl(row)
      if (!text.hasAttribute("data-coloured")) continue
      text.textContent = text.textContent
      text.removeAttribute("data-coloured")
    }
    queue.add(block)
    schedule()
  }
  watch(block)
}

// Every row not yet watched is watched: a row that comes near the screen queues its piece.
const watch = (block) => {
  observer ||= new IntersectionObserver((entries) => {
    for (const entry of entries) {
      if (!entry.isIntersecting) continue
      const block = blocks.get(entry.target.__block)
      if (block) queue.add(block)
    }
    schedule()
  }, {rootMargin: NEAR})

  for (const row of rowsOf(block)) {
    if (watched.has(row)) continue
    watched.add(row)
    row.__block = block.el
    observer.observe(row)
  }
}

const scan = (root) => {
  if (!(root instanceof Element)) return
  if (root.matches("[data-code-lang]")) register(root)
  for (const el of root.querySelectorAll("[data-code-lang]")) register(el)
}

// -- colouring what is near ---------------------------------------------------------------------

// One block at a time, yielding between blocks, so scrolling is never held up by colour.
const schedule = () => {
  if (scheduled) return
  scheduled = true
  setTimeout(async () => {
    scheduled = false
    const todo = [...queue]
    queue = new Set()
    for (const block of todo) {
      if (!block.el.isConnected) { blocks.delete(block.el); continue }
      try {
        await colour(block)
      } catch (error) {
        warn(`${block.lang}`, error)
      }
      await new Promise((resolve) => setTimeout(resolve, 0))
    }
  }, 0)
}

const nearScreen = (el) => {
  const rect = el.getBoundingClientRect()
  return rect.bottom > -800 && rect.top < window.innerHeight + 800
}

const colour = async (block) => {
  const name = await language(block)
  if (!name) return
  const shiki = await highlighter()
  if (!shiki) return
  switch (block.kind) {
    case "lines": return colourLines(shiki, name, block)
    case "patch": return colourPatch(shiki, name, block)
    case "stream": return colourStream(shiki, name, block)
    case "fence": return colourFence(shiki, name, block)
  }
}

// -- lines: one stream, in pieces of 200 ----------------------------------------------------------

const piecesOf = (els) => {
  const pieces = []
  for (let i = 0; i < els.length; i += CHUNK) pieces.push(els.slice(i, i + CHUNK))
  return pieces
}

const colourLines = async (shiki, name, block) => {
  const rows = rowsOf(block).map(textEl)
  const pieces = piecesOf(rows)
  // A piece's state is kept in `block.states` (the state after piece `index` is under `index + 1`); a
  // piece that is already coloured is skipped, and one that is not near the screen waits.
  for (let index = 0; index < pieces.length; index++) {
    const piece = pieces[index]
    if (piece.every((el) => !uncoloured(el))) continue
    if (!piece.some((el) => nearScreen(el))) continue
    // A piece's own state: from the piece before when that is known, else learnt from a bounded
    // run of the lines before it.
    let start = block.states.get(index)
    if (start === undefined && index > 0) {
      const before = rows.slice(Math.max(index * CHUNK - LOOKBACK, 0), index * CHUNK)
      start = await stateAfter(shiki, name, bounded(before.map(textOf)), undefined)
    }
    const after = await paint(shiki, name, piece.filter(uncoloured), start === undefined ? undefined : start)
    block.states.set(index + 1, after)
  }
}

// The last of `texts` that fit the lookback's bytes.
const bounded = (texts) => {
  let used = 0
  const kept = []
  for (let i = texts.length - 1; i >= 0; i--) {
    used += texts[i].length + 1
    if (used > LOOKBACK_BYTES) break
    kept.unshift(texts[i])
  }
  return kept
}

// -- a patch: each hunk on its own ------------------------------------------------------------------

const colourPatch = async (shiki, name, block) => {
  const hunks = []
  for (const row of rowsOf(block)) {
    if (row.classList.contains("diff-hunk")) hunks.push([])
    else if (hunks.length && !row.classList.contains("diff-line--meta")) hunks[hunks.length - 1].push(row)
  }
  for (const hunk of hunks) {
    if (!hunk.some((row) => nearScreen(row)) || hunk.every((row) => !uncoloured(textEl(row)))) continue
    const text = (row) => textEl(row)
    const added = hunk.filter((row) => !row.classList.contains("diff-line--del"))
    const removed = hunk.filter((row) => !row.classList.contains("diff-line--add"))
    await paint(shiki, name, added.map(text).filter(uncoloured), undefined).catch((e) => warn("a hunk", e))
    // Context lines were coloured with the new side's; the removed ones are the old file's.
    const only = removed.filter((row) => row.classList.contains("diff-line--del"))
    if (only.length) await paintOld(shiki, name, removed, text)
  }
}

// The old side of a hunk: its context and removed lines tokenised together, only the removed drawn.
const paintOld = async (shiki, name, removed, text) => {
  const els = removed.map(text)
  const texts = els.map(textOf)
  const {lines} = await shiki.tokenize(name, texts, undefined, MAX_LINE)
  removed.forEach((row, i) => {
    if (row.classList.contains("diff-line--del") && lines[i]) apply(els[i], texts[i], lines[i])
  })
}

// -- the whole-file view: the new file by line number ----------------------------------------------------

const colourStream = async (shiki, name, block) => {
  const rows = rowsOf(block)
  // Runs of lines of the new file whose numbers follow one another, and runs of lines put back.
  const runs = []
  let run = null
  for (const row of rows) {
    const number = row.dataset.line === undefined ? null : Number(row.dataset.line)
    const kind = number === null ? "old" : "new"
    const follows = run && run.kind === kind && (kind === "old" || number === run.last + 1)
    if (!follows) {
      run = {kind, rows: [], first: number, last: number}
      runs.push(run)
    }
    run.rows.push(row)
    if (number !== null) run.last = number
  }

  for (const run of runs) {
    if (!run.rows.some(nearScreen)) continue
    if (run.kind === "old") {
      const els = run.rows.map(textEl).filter(uncoloured)
      if (els.length) await paint(shiki, name, els, undefined)
      continue
    }
    for (let i = 0; i < run.rows.length; i += CHUNK) {
      const piece = run.rows.slice(i, i + CHUNK)
      if (!piece.some(nearScreen)) continue
      await colourPiece(shiki, name, block, piece)
    }
  }
}

// A piece of consecutive lines of the new file: from the state after the line before it, which is
// known when that line was coloured here and is asked of the server otherwise.
const colourPiece = async (shiki, name, block, piece) => {
  const first = Number(piece[0].dataset.line)
  const last = Number(piece[piece.length - 1].dataset.line)
  const els = piece.map(textEl)
  if (els.every((el) => !uncoloured(el)) && !piece.some((row) => row.hasAttribute("data-stale"))) return

  const start = await stateBefore(shiki, name, block, first)
  const after = await paint(shiki, name, els, start)
  const known = block.states.get(last)
  block.states.set(last, after)

  // What came after was coloured from a different place: it is coloured again, from here.
  if (known !== undefined && !shiki.sameState(known, after)) {
    let next = piece[piece.length - 1].nextElementSibling
    while (next && next.dataset.line === undefined) next = next.nextElementSibling
    while (next) {
      textEl(next).removeAttribute("data-coloured")
      next = next.nextElementSibling
    }
  }
}

const stateBefore = async (shiki, name, block, first) => {
  if (first <= 1) return undefined
  if (block.states.has(first - 1)) return block.states.get(first - 1)
  const lines = await askContext(block, first)
  const state = await stateAfter(shiki, name, lines, undefined)
  block.states.set(first - 1, state)
  return state
}

// The text before `first`, from the view's own hook, which asks the server (`ForgeWeb.WholeFile`).
// A view that does not answer colours from where it is, which is approximate and never wrong text.
const askContext = (block, first) =>
  new Promise((resolve) => {
    const timer = setTimeout(() => resolve([]), 8000)
    block.el.dispatchEvent(new CustomEvent("forge:code-context", {
      bubbles: true,
      detail: {before: first, done: (reply) => { clearTimeout(timer); resolve(reply?.lines || []) }},
    }))
  })

// -- a fenced block ---------------------------------------------------------------------------------

const MAX_FENCE = 200 * 1024

const colourFence = async (shiki, name, block) => {
  const code = block.el
  if (!uncoloured(code) || !nearScreen(code) || code.textContent.length > MAX_FENCE) return
  const text = code.textContent.replace(/\n$/, "")
  const {lines} = await shiki.tokenize(name, text.split("\n"), undefined, MAX_LINE)
  if (code.textContent.replace(/\n$/, "") !== text) return
  const nodes = []
  lines.forEach((tokens, i) => {
    if (i > 0) nodes.push(document.createTextNode("\n"))
    for (const [content, cls, bold, italic] of tokens) {
      if (!content) continue
      if (!cls && !bold && !italic) {
        nodes.push(document.createTextNode(content))
      } else {
        const span = document.createElement("span")
        span.className = [cls, bold && "syn-b", italic && "syn-i"].filter(Boolean).join(" ")
        span.textContent = content
        nodes.push(span)
      }
    }
  })
  if (code.textContent.endsWith("\n")) nodes.push(document.createTextNode("\n"))
  code.replaceChildren(...nodes)
  code.setAttribute("data-coloured", "")
}

// -- surviving a redraw -----------------------------------------------------------------------------------

const TEXT = ".code-text, .diff-text, code[data-code-lang]"

// A line whose text changed under an element the browser already watches (another file drawn into
// the same rows) fires no intersection and is no mutation of the block's own: its block is queued,
// with the states it had kept for the old text thrown away.
const requeue = (el) => {
  const root = el.closest("[data-code-lang]")
  const block = root && blocks.get(root)
  if (!block) return
  block.states.clear()
  queue.add(block)
  schedule()
}

// For `LiveSocket`'s `dom.onBeforeElUpdated(from, to)`: an element that was coloured and whose text
// the server draws unchanged keeps its coloured children, so a patch never leaves coloured code
// plain. Where the text changed the colour goes with it, and the block is coloured again.
export const keepColour = (from, to) => {
  if (!(from instanceof Element) || !from.matches(TEXT)) return
  if (from.textContent !== to.textContent) return requeue(from)
  if (!from.hasAttribute("data-coloured")) return
  to.replaceChildren(...[...from.childNodes].map((node) => node.cloneNode(true)))
  to.setAttribute("data-coloured", "")
}

// -- start ------------------------------------------------------------------------------------------------------

export const start = () => {
  scan(document.body)
  new MutationObserver((mutations) => {
    const known = new Set()
    for (const mutation of mutations) {
      const target = mutation.target
      if (!(target instanceof Element)) continue
      if (mutation.type === "attributes") {
        // `data-code-lang` of a block already on the page changed, or went.
        known.add(target)
        continue
      }
      // What colouring itself changes — the runs inside a line's text — is not news.
      if (target.closest(".code-text, .diff-text, code[data-coloured]")) continue
      for (const node of mutation.addedNodes) scan(node)
      // Rows added to a block already known: watched, so their piece is coloured when it is near.
      const block = target.closest("[data-code-lang]")
      if (block) known.add(block)
    }
    for (const block of known) register(block)
  }).observe(document.body, {
    childList: true,
    subtree: true,
    attributes: true,
    attributeFilter: ["data-code-lang"],
  })
}
