(() => {
  const vis = (e) => !!e && e.getClientRects().length > 0 && getComputedStyle(e).visibility !== "hidden" && e.getBoundingClientRect().height > 0;
  const rect = (e) => e.getBoundingClientRect();
  const section = (title) => [...document.querySelectorAll(".bb-section")].find((s) => s.textContent.trim().startsWith(title));
  const out = { cards: [] };
  const call = section("Captain's Call"), charted = section("Charted Next");
  const rest = [section("Underway"), section("Recently Landed")];
  const main = document.querySelector(".bb-main"), cs = getComputedStyle(main);
  out.callWidthRatio = rect(call).width / (rect(main).width - parseFloat(cs.paddingLeft) - parseFloat(cs.paddingRight));
  out.callAboveCharted = rect(call).bottom <= rect(charted).top;
  out.chartedAboveRest = rest.every((s) => rect(charted).bottom <= rect(s).top);
  const cards = [...document.querySelectorAll(".bb-decision")];
  out.titleSize = getComputedStyle(cards[0].querySelector(".bb-decision__title")).fontSize;
  cards.forEach((c, i) => {
    cards.forEach((other, j) => { other.hidden = i !== j; });
    const r = {};
    const today = c.querySelector(".bb-ba__box--today"), after = c.querySelector(".bb-ba__box--after");
    r.todayVisible = vis(today) && today.textContent.includes("TODAY-" + (i + 1));
    r.afterVisible = vis(after) && after.textContent.includes("AFTER-" + (i + 1));
    r.sideBySide = !!today && !!after && rect(today).right < rect(after).left && Math.abs(rect(today).top - rect(after).top) < 2;
    r.afterLabel = after ? after.querySelector("b").textContent : "";
    const radios = [...c.querySelectorAll("input[type=radio]")];
    const note = c.querySelector("input[name=note]");
    const button = c.querySelector("button[type=submit]");
    const more = c.querySelector("details.bb-more");
    r.noteVisible = vis(note);
    const first = c.querySelector(".bb-opt__hint");
    r.optionsInFull = vis(first) && first.textContent.includes("CONSEQ-" + (i + 1) + "A");
    r.reconcileLast = radios.length > 0 && radios[radios.length - 1].value === "reconcile";
    r.recFirst = radios.length > 0 && !!radios[0].closest(".bb-opt").querySelector(".bb-opt__rec");
    if (more && note) {
      const tops = [today, c.querySelector(".bb-opts"), note, button, more].map((e) => rect(e).top);
      r.order = tops.every((t, k) => k === 0 || t > tops[k - 1]);
      r.moreLast = c.querySelector("form").lastElementChild === more;
      // a closed <details> still gives its content boxes, so ask checkVisibility
      const body = () => [...more.querySelectorAll("p")].find((p) => p.checkVisibility());
      r.moreClosedOnLoad = !more.open && !body();
      more.querySelector("summary").click();
      r.moreOpensWithHistory = !!body() && vis(more) && more.textContent.includes("BG-MARKER-" + (i + 1));
    }
    out.cards.push(r);
  });
  out.anchors = [...document.querySelectorAll(".bb-main a")].map((a) => ({ href: a.getAttribute("href"), target: a.target }));
  out.injected = !!document.querySelector(".bb-main img, .bb-more b, .bb-ctx b");
  window.__q = [];
  window.lavish = { queuePrompt: (p, c) => window.__q.push(c) };
  const f0 = cards[0].querySelector("form");
  const option = f0.querySelector(".bb-opt"), pick = option.querySelector("input");
  const link = option.querySelector(".bb-opt__hint a");
  out.linkPicks = null;
  if (link) {
    link.target = "";
    link.href = "#in-page";
    link.click();
    out.linkPicks = pick.checked;
  }
  option.querySelector(".bb-opt__label").click();
  out.labelPicks = pick.checked;
  const rec = f0.querySelector("input[value=reconcile]");
  if (rec) rec.click();
  const n0 = f0.querySelector("input[name=note]");
  if (n0) n0.value = "typed note";
  f0.requestSubmit();
  const f3 = cards[3].querySelector("form");
  f3.querySelector("input[value=yes]").click();
  f3.requestSubmit();
  out.answers = window.__q.map((x) => JSON.stringify(x.data));
  return JSON.stringify(out);
})()
