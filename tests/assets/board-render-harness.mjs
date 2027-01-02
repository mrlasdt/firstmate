// Render a built bearings board's shipped inline script under a minimal DOM
// shim and print what the renderer actually produced, so board behavior is
// asserted through the real template rather than by reading its source.
//
// Usage: node board-render-harness.mjs <built-board.html> [window-name]
// Prints one JSON document:
//   { stats:[{n,label}], captains_call:[text], underway:[{title,sub,badges}],
//     links:[href of every address linked on a Captain's Call card],
//     charted:[{title,sub,badges,pickable}], charted_sub, empty, more, error,
//     cards:[{key, title, question, badges, context:[{k,v}], lines:[{k,v}],
//             boxes:[{label,text}], options:[{label,hint,catch,rec}], note,
//             link_list:[href], front_links:[href], link_labels:[text],
//             placeholder, more:null|[{k,v}], answer:{prompt,data}|null,
//             replies:[{label,text}], controls:[name|type|value]}],
//     shown, picked:[id], window_name }
// "lines" are the card's labelled one-line rows, "link_list" the collected links
// row, "front_links" every anchor outside More details and "link_labels" the text
// of those anchors that is not their address. Each row's "wraps" says whether it
// shows its whole text. "more" is what the card's More details holds. "answer" is what the card
// queues when its first radio is checked and its form submitted. "key" and
// "controls" are what Lavish restores a card's state by across a refresh;
// "shown" is the visible card's index, "picked" the checked dispatch rows and
// "window_name" what the page left for its next load.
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
  createTextNode: (text) => { const n = new Node("#text"); n.textContent = text; return n; },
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
globalThis.window = { name: process.argv[3] || "" };
globalThis.TextEncoder = TextEncoder;

// The renderer is the first plain <script>; layout itself needs a real browser
// (tests/bearings-board-layout).
const scriptStart = html.indexOf("<script>") + "<script>".length;
const script = html.slice(scriptStart, html.indexOf("</script>", scriptStart));
new Function(script)();

const all = (n, match) => n.children.flatMap((c) => [...(match(c) ? [c] : []), ...all(c, match)]);
const badgesOf = (row) =>
  row.children
    .filter((c) => c.className.includes("fm-badge"))
    .map((c) => ({ tone: c.className.replace(/.*fm-badge--/, "").trim(), text: c.textContent }));

const strip = byId.get("bb-stats") || new Node("div");
const stats = strip.children.map((t) => {
  const split = t.children.filter((c) => c.className.includes("bb-stat__split")).map((c) => c.textContent);
  return {
    n: Number(t.children.find((c) => c.className.includes("bb-stat__num"))?.textContent),
    label: t.children.find((c) => c.className.includes("bb-stat__label"))?.textContent,
    ...(split.length ? { split } : {}),
  };
});

const rowsOf = (container) =>
  container.children
    .filter((r) => r.className.split(/\s+/).includes("bb-row"))
    .map((row) => {
      const main = row.children.find((c) => c.className.includes("bb-row__main"));
      return {
        title: main?.children.find((c) => c.className.includes("bb-row__title"))?.textContent ?? "",
        sub: main?.children.find((c) => c.className.includes("bb-row__sub"))?.textContent ?? "",
        badges: badgesOf(row),
        wraps: row.className.split(/\s+/).includes("bb-row--full"),
        pickable: row.children.some((c) => c.className.includes("bb-pick") && !c.className.includes("spacer")),
      };
    });

const uw = byId.get("bb-underway") || new Node("div");
const underway = rowsOf(uw);
const landed = rowsOf(byId.get("bb-landed") || new Node("div"));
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
const charted_sub = byId.get("bb-charted-sub")?.textContent ?? "";

// What the page restored on load, read before any card below is submitted.
const windowName = window.name;
const shown = (byId.get("bb-call") || new Node("div")).children
  .filter((n) => n.className.split(/\s+/).includes("bb-decision"))
  .findIndex((n) => !n.hidden);
const picked = ch.querySelectorAll(".bb-pick:checked").map((c) => c.value);

// Captain's Call cards: what each shows, and the answer queued by checking a
// radio and submitting.
const classOf = (n) => n.className.split(/\s+/);
const firstWith = (n, cls) => n.querySelectorAll("." + cls)[0];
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
    const context = card.querySelectorAll("bb-ctx__row").map((row) => ({
      k: firstWith(row, "bb-ctx__k").textContent, v: firstWith(row, "bb-ctx__v").textContent }));
    const boxes = card.querySelectorAll("bb-ba__box").map((box) => ({
      label: box.children[0].textContent, text: box.children[1].textContent }));
    const options = card.querySelectorAll("bb-opt").map((o) => ({
      label: firstWith(o, "bb-opt__label")?.textContent ?? "",
      hint: firstWith(o, "bb-opt__hint")?.textContent ?? "",
      catch: firstWith(o, "bb-opt__catch")?.textContent ?? "",
      rec: !!firstWith(o, "bb-opt__rec"),
    }));
    const details = firstWith(card, "bb-more");
    const more = details
      ? all(details, (c) => c.tagName === "h4").map((h) => ({
          k: h.textContent, v: h.parentNode.children[h.parentNode.children.indexOf(h) + 1].textContent }))
      : null;
    const note = all(card, (c) => c.tagName === "input" && c.name === "note").length === 1;
    const lines = card.querySelectorAll("bb-ln").map((row) => ({
      k: firstWith(row, "bb-ln__k").textContent, v: firstWith(row, "bb-ln__v").textContent }));
    const anchorsIn = (n) => all(n, (c) => c.tagName === "a").map((a) => a.href);
    const link_list = card.querySelectorAll("bb-links").flatMap(anchorsIn);
    const inMore = new Set(details ? all(details, (c) => c.tagName === "a") : []);
    const front = all(card, (c) => c.tagName === "a" && !inMore.has(c));
    const front_links = front.map((a) => a.href);
    const link_labels = front.filter((a) => a.textContent !== a.href).map((a) => a.textContent);
    const placeholder = all(card, (c) => c.tagName === "input" && c.name === "note")[0]?.placeholder ?? "";
    let answer = null;
    const replies = card.querySelectorAll("bb-reply").map((r) => ({
      label: r.children[0].textContent, text: r.children[1].textContent }));
    const form = all(card, (c) => c.tagName === "form")[0];
    const controls = form
      ? all(form, (c) => c.tagName === "input").map((c) => [c.name, c.type, c.type === "radio" ? c.value : ""].join("|"))
      : [];
    const radio = form && all(form, (c) => c.type === "radio")[0];
    if (radio) {
      radio.checked = true;
      form.handlers.submit({ preventDefault() {} });
      answer = queued.pop() ?? null;
    }
    return {
      key: form?.attributes["data-lavish-question"] ?? "",
      title: firstWith(card, "bb-decision__title")?.textContent ?? "",
      question: firstWith(card, "bb-decision__q")?.textContent ?? "",
      lines, link_list, front_links, link_labels, placeholder,
      badges: all(card, (c) => classOf(c).includes("fm-badge")).map((b) => b.textContent),
      context, boxes, options, note, more, answer, replies, controls,
    };
  });

const links = all(callNode, (c) => c.tagName === "a").map((a) => a.href);
process.stdout.write(
  JSON.stringify({ stats, captains_call, underway, landed, charted, charted_sub, empty, more, error: errorText, cards, links,
    shown, picked, window_name: windowName }) + "\n");
