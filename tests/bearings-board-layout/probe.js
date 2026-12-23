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
  // slice 3 (all cards visible at once) is measured first, as the page loads;
  // then every card is un-hidden so the brief and note checks judge each card on its own content
  out.allCardsVisibleAtOnce = cards.length === 5 && cards.every(vis);
  cards.forEach((c) => { c.hidden = false; });
  cards.forEach((c, i) => {
    const n = i + 1, r = {};
    if (n > 3) { out.cards.push(r); return; }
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
  // links (B): every anchor on the page, and whether payload HTML was injected
  out.anchors = [...document.querySelectorAll(".bb-main a")].map((a) => ({
    href: a.getAttribute("href"), text: a.textContent, target: a.target, rel: a.rel }));
  out.injected = !!document.querySelector(".bb-main b, .bb-main img");
  out.ftpText = document.querySelector(".bb-main").textContent.includes("ftp://example.com/x");
  // note box (C): a visible text input named note on every decision card (cards 1-4), none on the merge card (5)
  out.notes = cards.map((c) => { const i = c.querySelector("input[name=note]"); return { present: !!i, visible: vis(i) }; });
  // counts (D): open and close More details twice on card 1, Brief me once on card 4
  const mdBtn = [...cards[0].querySelectorAll("button")].find((b) => /more details|hide details/i.test(b.textContent));
  if (mdBtn) { mdBtn.click(); mdBtn.click(); }
  const bm = [...cards[3].querySelectorAll("button")].find((b) => /brief me/i.test(b.textContent));
  if (bm) bm.click();
  window.__q = [];
  window.lavish = { queuePrompt: (p, c) => window.__q.push({ p, c }) };
  const f0 = cards[0].querySelector("form");
  const rec = f0.querySelector("input[type=radio][value=reconcile]");
  if (rec) rec.click();
  const n0 = f0.querySelector("input[name=note]");
  if (n0) n0.value = "typed note";
  f0.requestSubmit();
  const f3 = cards[3].querySelector("form");
  f3.querySelector("input[type=radio][value=yes]").click();
  f3.requestSubmit();
  out.answers = window.__q.map((x) => x.c.data);
  return JSON.stringify(out);
})()
