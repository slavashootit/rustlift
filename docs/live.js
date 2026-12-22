/* Rustlift on its own page. Disk 1 is this page. The others are "in the drawer": the pages of my other apps, read on the first search. */
(() => {
  const en = document.documentElement.lang === "en";
  const T = en
    ? { ph: "Find on all disks", bar: "Path and search", path: "You are here", here: "This page", drawer: "in the drawer", n: (n, d) => n ? `Found ${n}${d ? `, ${d} of them on unplugged disks` : ""}` : "Nothing with this name on any disk", res: "Results", top: "Start" }
    : { ph: "Знайди на всіх дисках", bar: "Шлях і пошук", path: "Ти зараз тут", here: "Ця сторінка", drawer: "у шухляді", n: (n, d) => n ? `Знайдено ${n}${d ? `, з них ${d} на відключених дисках` : ""}` : "Такої назви нема на жодному диску", res: "Результати", top: "Початок" };
  const APPS = en
    ? [["Kadr", "Screenshots and screen recording"], ["Bufer", "Clipboard history"], ["Shepit", "Voice dictation"], ["Rozmova", "Call recording and transcripts"], ["Podykh", "Smooth fans for the Mac"], ["YT Grab", "Video downloads and subtitles"], ["Dotork", "Gestures on trackpad edges"], ["Trey", "Two rows instead of one Dock"]]
    : [["Kadr", "Скріншоти й запис екрана"], ["Bufer", "Історія буфера обміну"], ["Шепіт", "Диктування голосом", "Shepit"], ["Rozmova", "Запис і розшифровка дзвінків"], ["Подих", "Плавні вентилятори для Мака", "Podykh"], ["YT Grab", "Завантаження відео й субтитри"], ["Dotork", "Жести на краях трекпада"], ["Трей", "Два ряди замість одного Dock", "Trey"]];
  const I = { drive: '<rect x="3" y="7" width="18" height="10" rx="2.500"/><path d="M7 12h6"/><circle cx="17" cy="12" r=".8" fill="currentColor"/>', doc: '<path d="M7 3h7l4 4v14H7zM14 3v4h4M10 12h5M10 16h5"/>', dir: '<path d="M3 7a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z"/>', app: '<rect x="4" y="4" width="16" height="16" rx="4"/><path d="m9 15 3-7 3 7M10 13h4"/>', find: '<circle cx="11" cy="11" r="6.500"/><path d="m20 20-4-4"/>' };
  const svg = n => `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${I[n]}</svg>`;
  const flat = s => s.toLowerCase().replace(/[ʼ’`]/g, "'").replace(/\s+/g, " ").trim(), words = e => e ? e.textContent.replace(/\s+/g, " ").trim() : "";
  const bar = document.createElement("div"); bar.className = "fl"; bar.setAttribute("role", "region"); bar.setAttribute("aria-label", T.bar);
  bar.innerHTML = `<nav aria-label="${T.path}"><ol class="fl-path"></ol></nav><div class="fl-in">${svg("find")}<input type="text" role="combobox" aria-expanded="false" aria-controls="fl-list" aria-autocomplete="list" aria-label="${T.ph}" placeholder="${T.ph}" autocomplete="off" spellcheck="false"><kbd aria-hidden="true">⌘K</kbd><div class="fl-out" hidden><p class="fl-sum" role="status"></p><ul id="fl-list" role="listbox" aria-label="${T.res}"></ul></div></div>`;
  document.body.append(bar);
  const path = bar.querySelector(".fl-path"), input = bar.querySelector("input"), out = bar.querySelector(".fl-out"), list = bar.querySelector("ul"), sum = bar.querySelector(".fl-sum");

  // ---- the catalogue ----
  const index = (doc, disk, base) => [...doc.querySelectorAll("main section[id]")].flatMap(s => { const h = s.querySelector("h2"), dir = words(h).replace(/\.$/, ""); return [{ name: dir, text: words(s.querySelector(".intro")), dir: "", kind: "dir", disk, el: h, url: base + "#" + s.id }, ...[...s.querySelectorAll("h3")].map(x => { const c = x.cloneNode(true); c.querySelectorAll("kbd").forEach(k => k.remove()); return { name: words(c), text: words(x.parentElement.querySelector("p:last-of-type")), dir, kind: "doc", disk, el: x.closest(".row, .addon") || x, url: base + "#" + s.id }; })]; });
  const site = (name, alt) => new URL(`${en ? "../../" : "../"}${(alt || name).toLowerCase().replace(" ", "-")}/${en ? "en/" : ""}`, location.href).href;
  let files = [...index(document, "here", ""), ...APPS.map(([name, text, alt]) => ({ name, text, dir: "", kind: "app", disk: name, url: site(name, alt), alt }))];
  let asked = false;
  const plug = () => { if (asked) return; asked = true; APPS.forEach(([name, , alt]) => { const url = site(name, alt); fetch(url).then(r => r.ok ? r.text() : "").then(t => { if (!t) return; files.push(...index(new DOMParser().parseFromString(t, "text/html"), name, url)); if (!out.hidden && input.value) find(at); }).catch(() => {}); }); };

  let hits = [], at = 0, total = 0, far = 0;
  const esc = s => s.replace(/[&<>"]/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" })[c]);
  const mark = (s, q) => { const i = flat(s).indexOf(q); return i < 0 || flat(s).length !== s.length ? esc(s) : esc(s.slice(0, i)) + "<mark>" + esc(s.slice(i, i + q.length)) + "</mark>" + esc(s.slice(i + q.length)); };
  const around = (s, q) => { const i = flat(s).indexOf(q); return i > 40 ? "…" + s.slice(s.lastIndexOf(" ", i - 24) + 1) : s; };
  function find(keep) {
    const q = flat(input.value); if (!q) { hits = files.filter(f => f.disk === "here" && f.kind === "dir").concat(files.filter(f => f.kind === "app").slice(0, 3)); }
    else { const ws = q.split(" "); hits = files.map(f => { const n = flat(f.name + " " + (f.alt || "")), t = flat(f.text); if (!ws.every(w => n.includes(w) || t.includes(w))) return null; return { f, s: (n.startsWith(q) ? 0 : n.includes(q) ? 1 : ws.some(w => n.includes(w)) ? 2 : 3) + (f.disk === "here" ? 0 : .5) }; }).filter(Boolean).sort((a, b) => a.s - b.s).map(x => x.f); total = hits.length; far = hits.filter(h => h.disk !== "here").length; const near = hits.filter(h => h.disk === "here").slice(0, 5); hits = [...near, ...hits.filter(h => h.disk !== "here").slice(0, 12 - near.length)]; }
    at = typeof keep === "number" ? Math.min(keep, Math.max(0, hits.length - 1)) : 0; sum.textContent = T.n(total, far); sum.hidden = !q;
    list.innerHTML = hits.map((h, i) => `<li role="option" id="fl-${i}" aria-selected="${i === at}">${svg(h.kind)}<b>${mark(h.name, q)}</b><small>${mark(around(h.text || h.dir, q), q)}</small><span class="fl-disk">${h.disk === "here" ? T.here : h.disk}${h.disk === "here" ? "" : `<br><i>${T.drawer}</i>`}</span></li>`).join("");
    show(true);
  }
  const show = on => { out.hidden = !on; input.setAttribute("aria-expanded", String(on)); if (on && hits.length) input.setAttribute("aria-activedescendant", "fl-" + at); else input.removeAttribute("aria-activedescendant"); };
  const move = i => { const a = list.children; if (!a.length) return; a[at]?.setAttribute("aria-selected", "false"); at = (i + a.length) % a.length; a[at].setAttribute("aria-selected", "true"); a[at].scrollIntoView({ block: "nearest" }); input.setAttribute("aria-activedescendant", "fl-" + at); };
  function go(h) {
    if (!h) return; show(false); if (h.disk !== "here") { location.href = h.url; return; }
    input.blur(); const r = h.el.getBoundingClientRect(); scrollTo({ top: scrollY + r.top - innerHeight * .28, behavior: matchMedia("(prefers-reduced-motion: reduce)").matches ? "auto" : "smooth" });
    h.el.classList.remove("fl-hit"); void h.el.offsetWidth; h.el.classList.add("fl-hit"); setTimeout(() => h.el.classList.remove("fl-hit"), 2600);
  }
  input.addEventListener("focus", () => { plug(); find(); }); input.addEventListener("input", () => find());
  input.addEventListener("keydown", e => { if (e.key === "ArrowDown" || e.key === "ArrowUp") { e.preventDefault(); move(at + (e.key === "ArrowDown" ? 1 : -1)); } else if (e.key === "Enter") { e.preventDefault(); go(hits[at]); } else if (e.key === "Escape") { if (input.value) { input.value = ""; find(); } else { show(false); input.blur(); } } });
  list.addEventListener("pointermove", e => { const li = e.target.closest("li"); if (li) { const i = [...list.children].indexOf(li); if (i !== at) move(i); } });
  list.addEventListener("click", e => { const li = e.target.closest("li"); if (li) go(hits[[...list.children].indexOf(li)]); });
  addEventListener("pointerdown", e => { if (!bar.querySelector(".fl-in").contains(e.target)) show(false); });
  addEventListener("keydown", e => { if ((e.metaKey || e.ctrlKey) && e.code === "KeyK") { e.preventDefault(); input.focus(); input.select(); } });

  // ---- the path bar follows the page ----
  const secs = [...document.querySelectorAll("main section[id]")]; let was = "";
  function where() {
    const y = innerHeight * .4, s = secs.find(x => { const r = x.getBoundingClientRect(); return r.top <= y && r.bottom > y; });
    let row = null; if (s) for (const h of s.querySelectorAll("h3")) { const r = (h.closest(".row, .addon") || h).getBoundingClientRect(); if (r.top <= y && r.bottom > y) { row = h; break; } }
    const c = row?.cloneNode(true); c?.querySelectorAll("kbd").forEach(k => k.remove());
    const parts = [["Rustlift", "#"], s ? [words(s.querySelector("h2")).replace(/\.$/, ""), "#" + s.id] : [T.top, "#"], ...(c ? [[words(c), "#" + s.id]] : [])], key = parts.join("/");
    if (key === was) return; was = key; path.innerHTML = parts.map(([n, u], i) => `<li>${i ? "" : svg("drive")}<a href="${u}">${esc(n)}</a></li>`).join("");
  }
  let tick = 0; addEventListener("scroll", () => { if (!tick) tick = requestAnimationFrame(() => { tick = 0; where(); }); }, { passive: true }); where();
})();
