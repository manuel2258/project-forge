// The highlighter, as its own script (`assets/js/code_colour.js` loads it the first time code is near
// the screen, so a page with no code never downloads it). Shiki — VS Code's TextMate grammars on an
// Oniguruma engine compiled to WebAssembly — vendored by `bin/vendor-shiki`, bundled here with its
// engine, and given **forge's own theme**: not colours but marks, which `code_colour.js` turns into
// the classes `code.css` colours with the `--syntax-*` tokens in both themes.
//
// Grammars are not in this file. `load(id)` imports `/shiki/langs/<id>.mjs` from forge itself, one
// language at a time, only for a language that is shown, and nothing is ever fetched from another
// address (the page's content security policy would refuse it, and it is not asked).
import {createShikiPrimitiveAsync, codeToTokensBase, getLastGrammarState} from "@shikijs/primitive"
import {createOnigurumaEngine} from "@shikijs/engine-oniguruma"

// A theme whose "colours" are marks: a scope that carries structure gets one, and everything else
// the default, which is no class at all. Bold and italic ride on the font style.
const MARKS = {
  keyword: "#010000",
  module: "#020000",
  function: "#030000",
  string: "#040000",
  atom: "#050000",
  number: "#060000",
  comment: "#070000",
}
const PLAIN = "#ffffff"
const CLASSES = {
  [MARKS.keyword]: "syn-keyword",
  [MARKS.module]: "syn-module",
  [MARKS.function]: "syn-function",
  [MARKS.string]: "syn-string",
  [MARKS.atom]: "syn-atom",
  [MARKS.number]: "syn-number",
  [MARKS.comment]: "syn-comment",
}

const rule = (scope, foreground, extra = {}) => ({scope, settings: {foreground, ...extra}})

const THEME = {
  name: "forge",
  type: "dark",
  fg: PLAIN,
  bg: "#000000",
  settings: [
    {settings: {foreground: PLAIN}},
    rule(["keyword", "storage", "markup.heading"], MARKS.keyword),
    // Operators and punctuation stay ink, though TextMate files them under `keyword`.
    rule(["keyword.operator", "punctuation"], PLAIN),
    rule(["entity.name.type", "entity.name.class", "entity.name.namespace", "entity.name.tag",
      "entity.other.inherited-class", "support.class", "support.type"], MARKS.module),
    rule(["entity.name.function", "support.function"], MARKS.function),
    rule(["string", "markup.raw", "markup.inserted", "markup.underline.link"], MARKS.string),
    // Punctuation inside a string is part of the string.
    rule(["punctuation.definition.string"], MARKS.string),
    rule(["constant.language", "constant.other.symbol", "support.constant", "variable.other.constant",
      "entity.other.attribute-name", "constant.character"], MARKS.atom),
    rule(["constant.numeric", "markup.deleted"], MARKS.number),
    rule(["comment", "punctuation.definition.comment"], MARKS.comment),
    rule(["markup.bold"], PLAIN, {fontStyle: "bold"}),
    rule(["markup.italic"], PLAIN, {fontStyle: "italic"}),
  ],
}

const BOLD = 2
const ITALIC = 1

let primitive = null
const languages = new Map()

// One primitive, made once: the engine's WebAssembly is compiled the first time it is needed.
const start = () => {
  primitive ||= createShikiPrimitiveAsync({
    themes: [THEME],
    langs: [],
    engine: createOnigurumaEngine(import("@shikijs/engine-oniguruma/wasm-inlined")),
  })
  return primitive
}

const SAFE_ID = /^[a-z0-9-]+$/

window.ForgeShiki = {
  // Loads a grammar by its id, resolving to the language's name or null. The id is checked here
  // against the pattern the server only hands out (`ForgeWeb.CodeLanguage`), and the import is of
  // a path on this origin built from it and nothing else.
  load(id, base) {
    if (!SAFE_ID.test(id)) return Promise.resolve(null)
    if (!languages.has(id)) {
      languages.set(id, start().then(async (shiki) => {
        const url = base + "/" + id + ".mjs"
        const module = await import(url)
        const registrations = module.default
        await shiki.loadLanguage(...registrations)
        return registrations[registrations.length - 1].name
      }).catch((error) => {
        console.warn(`forge: the grammar ${id} did not load`, error)
        return null
      }))
    }
    return languages.get(id)
  },

  // `lines` (strings) as tokens, from `state` (the grammar's, nil for a file's start): `{lines, state}`,
  // one entry of runs for each string given, each run `[text, class, bold, italic]`, and `state` what
  // the next piece continues from. A string that holds a line break of its own (`\n`, `\r\n` or a lone
  // `\r`) is that many lines to the grammar and one entry to the caller: its pieces are tokenised as
  // lines and put back together with each break as a plain run, so the runs of an entry always spell
  // the string. A line of `maxLine` characters or more is left plain and the state carries over it.
  async tokenize(name, lines, state, maxLine) {
    const shiki = await start()
    // Each string as its pieces and the breaks between them (`split` with a group keeps the breaks).
    const parts = lines.map((line) => line.split(/(\r\n|\r|\n)/))
    const pieces = parts.flatMap((part) => part.filter((_, i) => i % 2 === 0))
    const tokens = codeToTokensBase(shiki, pieces.join("\n"), {
      lang: name,
      theme: "forge",
      grammarState: state || undefined,
      tokenizeMaxLineLength: maxLine,
    })
    // `fontStyle` is a mask, and -1 when the theme did not say: that is no style, not every one.
    const runs = tokens.map((line) => line.map((token) => {
      const style = token.fontStyle > 0 ? token.fontStyle : 0
      return [
        token.content,
        CLASSES[(token.color || "").toLowerCase()] || null,
        (style & BOLD) !== 0,
        (style & ITALIC) !== 0,
      ]
    }))
    let next = 0
    return {
      lines: parts.map((part) => {
        const entry = []
        for (let i = 0; i < part.length; i++) {
          if (i % 2 === 0) entry.push(...(runs[next++] || []))
          else entry.push([part[i], null, false, false])
        }
        return entry
      }),
      state: getLastGrammarState(shiki, tokens),
    }
  },

  // Whether two states continue alike: what a prepended piece compares to know whether the piece
  // after it was coloured from the same place.
  sameState(a, b) {
    if (!a || !b) return a === b
    return JSON.stringify(a.getScopes()) === JSON.stringify(b.getScopes())
  },
}
