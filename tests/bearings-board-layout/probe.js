(() => {
  const vis = (e) => !!e && e.getClientRects().length > 0 && getComputedStyle(e).visibility !== "hidden" && e.getBoundingClientRect().height > 0;
  const textVisible = (root, needle) => {
    const w = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
    let n;
    while ((n = w.nextNode())) if (n.textContent.includes(needle) && vis(n.parentElement)) return true;
    return false;
  };
  const textEl = (root, needle) => {
    const w = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
    let n;
    while ((n = w.nextNode())) if (n.textContent.includes(needle)) return n.parentElement;
    return null;
  };
  const out = { cards: [], sections: {} };
  const cards = [...document.querySelectorAll(".bb-decision")];
  out.cardCount = cards.length;
  cards.forEach((c, i) => {
    const n = i + 1, r = {};
    r.cardVisible = vis(c);
    r.questionVisible = textVisible(c, "QUESTION-" + n);
    const q = textEl(c, "QUESTION-" + n);
    r.questionBold = !!q && parseInt(getComputedStyle(q).fontWeight, 10) >= 600;
    r.optionsVisible = textVisible(c, "CONSEQ-" + n + "A") && textVisible(c, "CONSEQ-" + n + "B");
    r.reasonVisible = textVisible(c, "REASON-" + n);
    r.bgHiddenOnLoad = !textVisible(c, "BG-MARKER-" + n);
    const btn = [...c.querySelectorAll("button")].find((b) => /more details/i.test(b.textContent));
    r.hasMoreDetails = !!btn;
    if (btn) { btn.click(); r.bgVisibleAfterClick = textVisible(c, "BG-MARKER-" + n); }
    out.cards.push(r);
  });
  const call = document.getElementById("bb-call").closest(".bb-section");
  const main = document.querySelector(".bb-main");
  const mr = main.getBoundingClientRect(), cs = getComputedStyle(main);
  const content = mr.width - parseFloat(cs.paddingLeft) - parseFloat(cs.paddingRight);
  const cr = call.getBoundingClientRect();
  out.callWidthRatio = cr.width / content;
  const names = { charted: "Charted Next", underway: "Underway", landed: "Recently Landed" };
  out.callFirst = true;
  for (const [k, title] of Object.entries(names)) {
    const sec = [...document.querySelectorAll(".bb-section")].find((s) => s.textContent.trim().startsWith(title));
    const s = out.sections[k] = {};
    s.found = !!sec;
    if (!sec) continue;
    const row = sec.querySelector(".bb-row");
    const head = sec.querySelector("summary, .bb-section__head");
    s.rowVisibleOnLoad = vis(row);
    s.headerHasCount = new RegExp("\\b" + { charted: 5, underway: 3, landed: 4 }[k] + "\\b").test(head.textContent);
    if (sec.getBoundingClientRect().top < cr.bottom - 1 && sec.getBoundingClientRect().top <= cr.top) out.callFirst = false;
    if (sec.getBoundingClientRect().top < cr.top) out.callFirst = false;
    head.click();
    s.rowVisibleAfterClick = vis(row);
  }
  out.allCardsVisibleAtOnce = cards.length === 3 && cards.every(vis);
  return JSON.stringify(out);
})()
