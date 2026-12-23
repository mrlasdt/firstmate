// Render a built bearings board's shipped inline script under a minimal DOM
// shim and print what the renderer actually produced, so board behavior is
// asserted through the real template rather than by reading its source.
//
// Usage: node board-render-harness.mjs <built-board.html>
// Prints one JSON document:
//   { stats:[{n,label}], captains_call:[text], underway:[{title,sub,badges}],
//     charted:[{title,sub,badges,pickable}], empty, more, error,
//     cards:[{title, badges, shown:[text], options:[{label,hint,rec,row,rowClickable}],
//             briefMe:null|{before:{hidden,expanded,label}, after:{...same},
//                           sections:[{k,v:[bullet]}], options:[{label,consequence:[bullet]}]},
//             answer:{prompt,data}|null}] }
// "shown" is the card's text before anything is expanded. "answer" is what the
// card queues when its first radio is checked and its form submitted.
import { readFileSync } from "node:fs";

const html = readFileSync(process.argv[2], "utf8");

class Node {
  constructor(tag) {
    this.tagName = tag;
    this.className = "";
    this.children = [];
    this.attributes = {};
    this._text = "";
    this.hidden = false;
    this.disabled = false;
    this.innerHTML = "";
    this.parentNode = null;
    this.type = "";
    this.value = "";
    this.checked = false;
    this.classList = {
      add: (c) => { this.className = (this.className + " " + c).trim(); },
      contains: (c) => this.className.split(/\s+/).includes(c),
      remove: (c) => { this.className = this.className.split(/\s+/).filter((x) => x && x !== c).join(" "); },
      toggle: (c, force) => {
        const classes = new Set(this.className.split(/\s+/).filter(Boolean));
        const enabled = force ?? !classes.has(c);
        if (enabled) classes.add(c); else classes.delete(c);
        this.className = [...classes].join(" ");
        return enabled;
      },
    };
  }
  get textContent() {
    return this.children.length
      ? this.children.map((c) => c.textContent).join("")
      : this._text;
  }
  set textContent(v) { this._text = String(v); this.children = []; }
  appendChild(n) { n.parentNode = this; this.children.push(n); return n; }
  setAttribute(k, v) { this.attributes[k] = v; }
  addEventListener(type, fn) { (this.handlers ||= {})[type] = fn; }
  click() { this.handlers?.click?.(); }
  querySelectorAll(sel) {
    const want = sel.replace(/^\./, "").replace(/:checked$/, "");
    const checkedOnly = sel.endsWith(":checked");
    const out = [];
    const walk = (n) => {
      for (const c of n.children) {
        if (c.className.split(/\s+/).includes(want) && (!checkedOnly || c.checked)) out.push(c);
        walk(c);
      }
    };
    walk(this);
    return out;
  }
}

const byId = new Map();
const dataNode = new Node("script");
dataNode.textContent = html
  .split('<script id="bearings-data" type="application/json">')[1]
  .split("</script>")[0];
byId.set("bearings-data", dataNode);

globalThis.document = {
  createElement: (tag) => new Node(tag),
  // Lazily mint any element the page asks for: the shim tracks whatever ids
  // the shipped template actually uses instead of pinning a fixed list.
  getElementById: (id) => {
    if (!byId.has(id)) {
      const n = new Node("div");
      new Node("div").appendChild(n);
      byId.set(id, n);
    }
    return byId.get(id);
  },
  querySelector: (sel) => {
    const id = "sel:" + sel;
    if (!byId.has(id)) byId.set(id, new Node("div"));
    return byId.get(id);
  },
};
globalThis.window = {};
globalThis.TextEncoder = TextEncoder;

// The shipped renderer is the first plain <script>; the fork's local block is a
// separate <script id="bb-local"> that needs a real browser (tests/bearings-board-layout).
const scriptStart = html.indexOf("<script>") + "<script>".length;
const script = html.slice(scriptStart, html.indexOf("</script>", scriptStart));
new Function(script)();

const all = (n, match) => n.children.flatMap((c) => [...(match(c) ? [c] : []), ...all(c, match)]);
const visibleText = (n) =>
  n.hidden ? [] : n.children.length ? n.children.flatMap(visibleText) : n.textContent ? [n.textContent] : [];

const badgesOf = (row) =>
  row.children
    .filter((c) => c.className.includes("fm-badge"))
    .map((c) => ({ tone: c.className.replace(/.*fm-badge--/, "").trim(), text: c.textContent }));

const strip = byId.get("bb-stats") || new Node("div");
const stats = strip.children.map((t) => ({
  n: Number(t.children.find((c) => c.className.includes("bb-stat__num"))?.textContent),
  label: t.children.find((c) => c.className.includes("bb-stat__label"))?.textContent,
}));

const rowsOf = (container) =>
  container.children
    .filter((r) => r.className.split(/\s+/).includes("bb-row"))
    .map((row) => {
      const main = row.children.find((c) => c.className.includes("bb-row__main"));
      return {
        title: main?.children.find((c) => c.className.includes("bb-row__title"))?.textContent ?? "",
        sub: main?.children.find((c) => c.className.includes("bb-row__sub"))?.textContent ?? "",
        badges: badgesOf(row),
        pickable: row.children.some((c) => c.className.includes("bb-pick") && !c.className.includes("spacer")),
      };
    });

const uw = byId.get("bb-underway") || new Node("div");
const underway = rowsOf(uw);
const captains_call = (byId.get("bb-call") || new Node("div")).children
  .filter((n) => n.className.split(/\s+/).includes("bb-decision"))
  .map((n) => n.textContent);

const ch = byId.get("bb-charted") || new Node("div");
const charted = rowsOf(ch);
// A fail-closed render replaces the page body instead of the board sections, so
// surface it rather than reporting an empty board as a successful render.
const errorText = [...byId.entries()]
  .filter(([k]) => k.startsWith("sel:"))
  .flatMap(([, n]) => n.children.map((c) => c.textContent))
  .join(" ");
const empty = ch.children.filter((c) => c.className.includes("bb-empty")).map((c) => c.textContent);
const more = ch.children.filter((c) => c.className.includes("bb-morechip")).map((c) => c.textContent);

// Captain's Call cards: what shows by default, the "brief me" view opened by a
// real click, and the answer queued by checking a radio and submitting.
const classOf = (n) => n.className.split(/\s+/);
const firstWith = (n, cls) => n.querySelectorAll("." + cls)[0];
const textsOf = (n) => all(n, (c) => classOf(c).includes("bb-brief__li")).map((li) => li.textContent);
globalThis.FormData = class {
  constructor(form) {
    this.values = new Map();
    for (const input of all(form, (c) => c.tagName === "input")) {
      if (input.type !== "radio" || input.checked) this.values.set(input.name, input.value);
    }
  }
  get(name) { return this.values.get(name) ?? null; }
};
const queued = [];
window.lavish = { queuePrompt: (prompt, opts) => queued.push({ prompt, data: opts.data }) };
const callNode = byId.get("bb-call") || new Node("div");
const cards = callNode.children
  .filter((c) => classOf(c).includes("bb-decision"))
  .map((card) => {
    const shown = visibleText(card);
    const me = firstWith(card, "bb-brief__me");
    const full = firstWith(card, "bb-brief__full");
    let briefMe = null;
    if (me && full) {
      const state = () => ({ hidden: full.hidden, expanded: me.attributes["aria-expanded"], label: me.textContent });
      const before = state();
      me.click();
      const after = state();
      briefMe = {
        before, after,
        sections: full.children.map((sec) => ({
          k: firstWith(sec, "bb-brief__k")?.textContent ?? "",
          v: firstWith(sec, "bb-brief__opt") ? [] : textsOf(sec),
        })),
        options: full.querySelectorAll("bb-brief__opt").map((o) => ({
          label: firstWith(o, "bb-brief__optname")?.textContent ?? "",
          consequence: textsOf(o),
        })),
      };
    }
    const options = card.querySelectorAll("bb-opt").map((o) => ({
      label: firstWith(o, "bb-opt__label")?.textContent ?? "",
      hint: firstWith(o, "bb-opt__hint")?.textContent ?? "",
      rec: !!firstWith(o, "bb-opt__rec"),
      row: o.tagName,
      rowClickable: [o, ...all(o, (c) => c.tagName !== "input")].some((n) => !!n.handlers?.click),
    }));
    let answer = null;
    const form = all(card, (c) => c.tagName === "form")[0];
    const radio = form && all(form, (c) => c.type === "radio")[0];
    if (radio) {
      radio.checked = true;
      form.handlers.submit({ preventDefault() {} });
      answer = queued.pop() ?? null;
    }
    return {
      title: firstWith(card, "bb-decision__title")?.textContent ?? "",
      badges: all(card, (c) => classOf(c).includes("fm-badge")).map((b) => b.textContent),
      shown, options, briefMe, answer,
    };
  });

process.stdout.write(
  JSON.stringify({ stats, captains_call, underway, charted, empty, more, error: errorText, cards }) + "\n");
