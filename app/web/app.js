// SMC Desk - read-only dashboard. Talks only to the local server (/api/...).
const IST_OFF = 19800;                       // chart axis shows IST
const STEP_NAMES = ["4H sweep (07:30/11:30/15:30/19:30)", "Valid OB (4H–3M, R1/R2)", "Touch → 1M CISD → OB+FVG tap", "Entry close beyond OB · SL swing · TP 1:2"];
const TF_SEC = { M1: 60, M5: 300, M15: 900, H1: 3600, H4: 14400 };

let state = { overview: null, filter: "all" };
let timers = [];
let chartCtx = null;
const lastBid = {};                          // for the price flash
let dashRendered = false;                    // card entrance animation only on the first paint

// ---------- helpers ----------
const $ = (s) => document.querySelector(s);
const esc = (s) => String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
const fmtIST = (t, withDate = false) => !t ? "–" : new Intl.DateTimeFormat("en-IN", {
  timeZone: "Asia/Kolkata", hour: "2-digit", minute: "2-digit", hour12: false,
  ...(withDate ? { day: "numeric", month: "short" } : {}),
}).format(new Date(t * 1000));
const px = (v, d) => (v === undefined || v === null || v === 0) ? "–" : Number(v).toFixed(d);
const money = (v) => (v >= 0 ? "+" : "−") + "$" + Math.abs(v).toFixed(2);
const until = (t, now) => {
  const m = Math.round((t - now) / 60);
  if (m < 0) return m > -60 ? `${-m}m ago` : `${Math.floor(-m / 60)}h ago`;
  if (m < 60) return `in ${m}m`;
  return `in ${Math.floor(m / 60)}h ${m % 60}m`;
};
// ---------- data source ----------
// On the laptop the page talks to the local server. Installed on the phone (GitHub Pages) it reads
// the snapshot the laptop pushes to the Apps Script relay, using the read-only key from the QR code.
const REMOTE = location.hostname.endsWith(".github.io");
const REMOTE_TFS = ["M1", "M5"];
let relay = null, snap = null, snapAt = 0, snapLoading = null;
if (REMOTE) {
  try {
    const h = location.hash;
    if (h.startsWith("#key=")) {
      const o = JSON.parse(atob(h.slice(5).replace(/-/g, "+").replace(/_/g, "/")));
      if (/^https:\/\/script\.google\.com\/macros\/s\/[\w-]+\/exec$/.test(o.u) && o.k) localStorage.setItem("smc_cfg", JSON.stringify({ u: o.u, k: o.k }));
      history.replaceState(null, "", location.pathname);
    }
  } catch (e) { /* bad QR */ }
  try { relay = JSON.parse(localStorage.getItem("smc_cfg")); snap = JSON.parse(localStorage.getItem("smc_snap")); } catch (e) { /* none */ }
}

async function loadSnap() {
  if (snap && Date.now() - snapAt < 10000) return snap;
  if (!snapLoading) snapLoading = (async () => {
    try {
      const j = await (await fetch(relay.u, { method: "POST", body: JSON.stringify({ view: relay.k }), credentials: "omit", cache: "no-store" })).json();
      if (j.error === "key") { localStorage.removeItem("smc_cfg"); relay = null; throw new Error("This phone's key is no longer valid – scan the new QR code."); }
      if (!j.ok) throw new Error(j.error === "empty" ? "Laptop has not sent data yet." : j.error);
      snap = j.snap; snapAt = Date.now();
      try { localStorage.setItem("smc_snap", JSON.stringify(snap)); } catch (e) { /* quota */ }
    } finally { snapLoading = null; }
    return snap;
  })();
  try { return await snapLoading; } catch (e) { if (snap) return snap; throw e; }
}

// chart candles live in their own relay blob (updated once a minute), fetched only for the pair page
let cand = null, candAt = 0, candLoading = null;
async function relayCandles() {
  if (cand && Date.now() - candAt < 30000) return cand;
  if (!candLoading) candLoading = (async () => {
    try {
      const j = await (await fetch(relay.u, { method: "POST", body: JSON.stringify({ view: relay.k, part: "c" }), credentials: "omit", cache: "no-store" })).json();
      if (j.ok) { cand = j.candles.c; candAt = Date.now(); }
    } finally { candLoading = null; }
    return cand;
  })();
  try { return await candLoading; } catch (e) { return cand; }
}

async function api(path) {
  if (!REMOTE) {
    const r = await fetch(path, { cache: "no-store" });
    if (!r.ok) throw new Error((await r.text()) || r.statusText);
    return r.json();
  }
  if (!relay) throw new Error("Not connected – scan the QR code from the laptop.");
  const s = await loadSnap(), u = new URL(path, location.href), q = u.searchParams;
  if (u.pathname.endsWith("/api/overview")) return { ...s.overview, now: Math.floor(Date.now() / 1000), snap_ts: s.ts };
  if (u.pathname.endsWith("/api/trades")) { if (!s.trades) throw new Error("Trades not available yet."); return s.trades; }
  if (u.pathname.endsWith("/api/candles")) {
    const c = ((await relayCandles()) || {})[q.get("symbol")] || {}, tf = q.get("tf");
    const bars = (c[tf] || []).map(([time, open, high, low, close]) => ({ time, open, high, low, close }));
    return { bars: q.get("count") && +q.get("count") < 10 ? bars.slice(-3) : bars, prev4h: c.prev4h || null };
  }
  throw new Error("not available on the phone");
}
function every(ms, fn) { fn(); timers.push(setInterval(fn, ms)); }
let routeGen = 0;                                  // user 15 Dec: a late answer of the old page must not repaint the new page
function stopTimers() { timers.forEach(clearInterval); timers = []; }
function banner(msg) { const b = $("#banner"); b.textContent = msg || ""; b.classList.toggle("hidden", !msg); }

// opening screen: stays for its animation, then leaves as soon as data is on screen (max 6 s)
function hideSplash() {
  const el = document.getElementById("splash");
  if (!el || el.classList.contains("out")) return;
  setTimeout(() => { el.classList.add("out"); setTimeout(() => el.remove(), 700); },
    Math.max(0, (window.__splashUntil || 0) - Date.now()));
}
setTimeout(hideSplash, 6000);

// last data from the previous visit: shown at once, no loading screen
try {
  const c = REMOTE ? (snap && { ...snap.overview, now: Math.floor(Date.now() / 1000), snap_ts: snap.ts })
                   : JSON.parse(localStorage.getItem("smc_ov") || "null");
  if (c && c.symbols) state.overview = c;
} catch (e) { /* none */ }

async function loadOverview() {
  try {
    state.overview = await api("/api/overview");
    if (!REMOTE) try { localStorage.setItem("smc_ov", JSON.stringify(state.overview)); } catch (e) { /* quota */ }
    hideSplash();
    let age = state.overview.mt5_age;
    if (REMOTE) {
      const old = state.overview.now - state.overview.snap_ts;
      age = old > 90 ? old : 0;
      banner(old > 90 ? `Laptop offline – last update ${until(state.overview.snap_ts, state.overview.now)}` : "");
    } else banner(age === null ? "Connecting to MT5…" : age > 20 ? `MT5 is slow to answer – account / positions are ${Math.round(age)}s old` : "");
    const a = state.overview.account;
    const el = $("#acct");
    el.classList.toggle("off", !a || age === null || age > 20);
    if (a) el.innerHTML = `<span class="dot"></span><span class="pill">${a.demo ? "DEMO" : "REAL"}</span>
      <span class="hide-m">Equity</span> <b class="num">$${a.equity.toLocaleString("en-US", { minimumFractionDigits: 2, maximumFractionDigits: 2 })}</b>`;
  } catch (e) {
    $("#acct").classList.add("off");
    banner("Cannot reach MT5 / server: " + e.message);
  }
  return state.overview;
}

function flashClass(sym, bid) {
  const prev = lastBid[sym];
  lastBid[sym] = bid;
  if (prev === undefined || bid === undefined || prev === bid) return "";
  return bid > prev ? "flash-up" : "flash-down";
}

// ---------- Pairs dashboard ----------
function setupInfo(s) {
  const bull = s.dir === 1;
  if (s.stale) return { cls: "idle", tag: `<span class="tag warn">EA OFF</span>` };
  if (!s.active) return { cls: "idle", tag: `<span class="tag idle">WAITING</span>` };
  if (s.step >= 5) { const r = resultOf(s); return { cls: "idle fin", tag: `<span class="rs ${r.k}">${r.lbl}</span>` }; }   // user 16 Dec: finished ≠ live
  return { cls: "live", tag: `<span class="tag ${bull ? "bull" : "bear"}"><span class="live"></span>${bull ? "BULLISH" : "BEARISH"}</span>` };
}

function nextNews(s, now) {
  return (s.news || []).filter((n) => n.t >= now - 300).sort((a, b) => a.t - b.t)[0];
}

function tracker(step) {
  return `<div class="track">${STEP_NAMES.map((n, i) => {
    const cls = i < step ? (i === step - 1 ? "done cur" : "done") : i === step ? "next" : "";
    return `<div class="st ${cls}"><i></i></div>`;
  }).join("")}</div>`;
}

function newsChip(n, now) {
  if (!n) return "";
  const soon = n.t - now < 1800 && n.t >= now;
  return `<div class="news ${n.imp === 2 ? "hi" : "md"} ${soon ? "soon" : ""}"><span class="nd"></span>
    <span class="txt">${esc(n.cur)} ${esc(n.name)}${n.f || n.p ? `<br><small class="num">Forecast ${esc(n.f || "–")} · Previous ${esc(n.p || "–")}</small>` : ""}</span><span class="when num">${fmtIST(n.t)} · ${until(n.t, now)}</span></div>`;
}

// compact card: one line for idle pairs, three for live setups; border colour = upcoming news (red / orange)
function card(s, now, i, enter) {
  const info = setupInfo(s);
  const step = s.active ? Math.min(s.step, 4) : 0;
  const nn = nextNews(s, now);
  const news = nn && nn.t - now <= 1800 ? nn : null;   // user 7 Dec: colour only from 30 min before (red / orange), details inside
  const ncls = (news ? (news.imp === 2 ? "n-hi" : "n-md") : "") + (s.day_news === 2 ? " d-hi" : s.day_news === 1 ? " d-md" : "");   // user 15 Dec: today's news day colour
  let body = "";
  if (finished(s)) {   // user 16 Dec: finished = compact, one reason line (no tracker - it left big gaps in the grid)
    const r = resultOf(s);
    body += `<div class="fin-l small">${esc(r.t.replace(/^(INVALID|Cancelled|EXPIRED):\s*/i, ""))} · sweep ${fmtIST(s.sweep + 60)}</div>`;
  } else if (s.active) {
    const stage = s.step >= 5 ? "Done" : step >= 4 ? "In trade" : `Next: ${STEP_NAMES[step]}`;
    body += `<div class="trk">${tracker(step)}<span class="stage">${stage}</span></div>
      <div class="meta"><span>Sweep <b class="num">${fmtIST(s.sweep + 60)}</b></span><span>Level <b class="num">${px(s.level, s.digits)}</b></span></div>`;
    if (s.ep > 0 && s.es >= 1)
      body += `<div class="plan num"><div class="e"><span>Entry</span>${px(s.ep, s.digits)}</div><div class="s"><span>Stop</span>${px(s.sl, s.digits)}</div><div class="t"><span>Target</span>${px(s.tp, s.digits)}</div></div>`;
  }
  const pos = (s.positions || [])[0], ord = (s.orders || [])[0];
  let trade = "";
  if (pos) trade = `<span class="tag info">${pos.side} ${pos.volume}</span><span class="num ${pos.profit >= 0 ? "up" : "down"}" style="margin-left:auto;font-weight:700">${money(pos.profit)}</span>`;
  else if (ord) trade = `<span class="tag info">${esc(ord.type)}</span><span class="small num" style="margin-left:auto">@ ${px(ord.price, s.digits)}</span>`;
  else if (s.step >= 5 && s.active && /TP|SL/.test(s.lines[4]) && !/INVALID|Cancel/i.test(s.lines[4])) trade = `<span class="res ${/TP/.test(s.lines[4]) ? "tp" : /SL/.test(s.lines[4]) ? "sl" : ""}">${/TP/.test(s.lines[4]) ? "🏆" : "❌"} ${esc(s.lines[4])}</span>`;
  // price + change are filled in by livePrices(), so a tick does not rebuild the card
  return `<a class="card ${info.cls} ${ncls} ${enter ? "enter" : ""}" style="--i:${i}" data-sym="${esc(s.symbol)}" href="#/s/${encodeURIComponent(s.symbol)}">
    <div class="chead"><span class="sym">${esc(s.symbol)}</span>${info.tag}${s.day_news === 2 ? `<span class="dn hi" title="red news today – no trade">🔴</span>` : s.day_news === 1 ? `<span class="dn md" title="orange news today">🟠</span>` : ""}
      <span class="right"><span class="price num"></span><span class="chg num"></span></span></div>
    ${body}
    ${trade ? `<div class="row">${trade}</div>` : ""}
    ${news ? `<div class="news ${news.imp === 2 ? "hi" : "md"} soon"><span class="nd"></span><span class="txt">${news.imp === 2 ? "Red" : "Orange"} news</span><span class="when num">${fmtIST(news.t)} · ${until(news.t, now)}</span></div>` : ""}
  </a>`;
}

function summary(o) {
  const now = o.now;
  const active = o.symbols.filter(liveSetup);
  const pos = o.symbols.flatMap((s) => s.positions || []);
  const ords = o.symbols.flatMap((s) => s.orders || []);
  const pl = pos.reduce((a, p) => a + p.profit, 0);
  const news = o.symbols.flatMap((s) => (s.news || []).map((n) => ({ ...n }))).filter((n) => n.t >= now).sort((a, b) => a.t - b.t)[0];
  const a = o.account;
  return `<div class="summary">
    <div class="tile"><div class="lbl">Equity</div><div class="val num">${a ? "$" + a.equity.toLocaleString("en-US", { maximumFractionDigits: 0 }) : "–"}</div>
      <div class="sub">Balance ${a ? "$" + a.balance.toFixed(2) : "–"}</div></div>
    <div class="tile"><div class="lbl">Live setups</div><div class="val num">${active.length}<span class="small"> / ${o.symbols.length}</span></div>
      <div class="sub">${active.filter((s) => s.dir === 1).length} buy · ${active.filter((s) => s.dir !== 1).length} sell · ${o.symbols.filter(finished).length} finished · ${o.symbols.filter((s) => s.day_news === 2).length} red-day pairs</div></div>
    <div class="tile"><div class="lbl">Open trades</div><div class="val num ${pos.length ? (pl >= 0 ? "up" : "down") : ""}">${pos.length ? money(pl) : pos.length}</div>
      <div class="sub">${pos.length} positions · ${ords.length} pending</div></div>
    <div class="tile"><div class="lbl">Next news</div><div class="val num" style="font-size:18px">${news ? until(news.t, now).replace(/^in /, "") : "–"}</div>
      <div class="sub">${news ? `${news.imp === 2 ? "🔴" : "🟠"} ${esc(news.cur)} ${esc(news.name)}` : "No red / orange news"}</div></div>
  </div>`;
}

function renderDash() {
  const o = state.overview;
  if (!o) return;
  const now = o.now;
  let list = [...o.symbols];
  const rank = (s) => (s.positions?.length ? 1000 : 0) + (s.orders?.length ? 500 : 0)
    + (liveSetup(s) ? 100 + s.step * 20 : finished(s) ? 50 : 0) + (isNews(s) ? 5 : 0)
    - (s.day_news === 2 ? 100000 : 0);   // user 15 Dec: red news day pairs always at the bottom, even with a setup
  const isNews = (s) => { const n = nextNews(s, now); return n && n.t - now < 3600; };
  list.sort((a, b) => rank(b) - rank(a) || a.symbol.localeCompare(b.symbol));
  // user 15 Dec: while scrolled down keep the cards where they are (re-sort only at the top of the page)
  const grid = $("#grid");
  if (dashRendered && grid && window.scrollY > 40 && grid.children.length) {
    const pos = new Map([...grid.children].map((c, i) => [c.dataset.sym, i]));
    list.sort((a, b) => (pos.get(a.symbol) ?? 1e9) - (pos.get(b.symbol) ?? 1e9));
  }
  const isTrade = (s) => s.positions?.length || s.orders?.length;
  if (state.filter === "active") list = list.filter(liveSetup);
  if (state.filter === "done") list = list.filter(finished);
  if (state.filter === "trades") list = list.filter(isTrade);
  if (state.filter === "news") list = list.filter(isNews);
  const count = (f) => o.symbols.filter(f).length;
  const chips = [
    ["all", "All", o.symbols.length], ["active", "Live setups", count(liveSetup)], ["done", "Finished", count(finished)],
    ["trades", "Trades", count(isTrade)], ["news", "News 1h", count(isNews)],
  ].map(([k, t, n]) => `<span class="chip ${state.filter === k ? "on" : ""}" data-f="${k}">${t}<b>${n}</b></span>`).join("");
  const enter = !dashRendered || !$("#grid");
  if (enter) {   // build the frame once; later refreshes only patch what changed
    $("#view").innerHTML = `<div class="page"><div id="sum"></div>
      <div class="bar"><div class="seg" id="chips"></div><span class="spacer"></span><span class="clock num" id="clock"></span></div>
      <div class="grid" id="grid"></div><div class="empty hidden" id="none">Nothing here right now.</div></div>`;
    $("#chips").onclick = (e) => { const c = e.target.closest(".chip"); if (c) { state.filter = c.dataset.f; renderDash(); } };
  }
  setHTML($("#sum"), summary(o));
  setHTML($("#chips"), chips);
  $("#clock").textContent = `${fmtIST(now, true)} IST`;
  patchList($("#grid"), list.map((s, i) => [s.symbol, card(s, now, i, enter)]));
  $("#none").classList.toggle("hidden", list.length > 0);
  livePrices(list);
  dashRendered = true;
}

// user 15 Dec: a refresh must not throw the page back to the top / tables back to the left
function keepScroll(el, html) {
  if (el._h === html) return;
  const y = window.scrollY, xs = [...el.querySelectorAll(".tablewrap")].map((t) => t.scrollLeft);
  el.innerHTML = html; el._h = html;
  el.querySelectorAll(".tablewrap").forEach((t, i) => { if (xs[i]) t.scrollLeft = xs[i]; });
  if (window.scrollY !== y) window.scrollTo(0, y);
}
function setHTML(el, html) { if (el._h !== html) { el.innerHTML = html; el._h = html; } }

// keyed update: only cards whose markup changed are replaced, the rest stay (animations keep running, no flicker)
function patchList(box, items) {
  const old = new Map([...box.children].map((c) => [c.dataset.sym, c]));
  let prev = null;
  for (const [key, html] of items) {
    let el = old.get(key);
    old.delete(key);
    if (!el || el._h !== html) {
      const t = document.createElement("template");
      t.innerHTML = html.trim();
      const n = t.content.firstElementChild;
      n._h = html;
      if (el) el.replaceWith(n);
      el = n;
    }
    const want = prev ? prev.nextElementSibling : box.firstElementChild;
    if (want !== el) box.insertBefore(el, want);
    prev = el;
  }
  old.forEach((el) => el.remove());
}

function livePrices(list) {
  for (const s of list) {
    const c = document.querySelector(`.card[data-sym="${CSS.escape(s.symbol)}"]`);
    if (!c) continue;
    const p = c.querySelector(".price"), g = c.querySelector(".chg");
    const txt = px(s.bid, s.digits);
    if (p.textContent !== txt) {
      const f = flashClass(s.symbol, s.bid);
      p.textContent = txt;
      if (f) { p.classList.remove("flash-up", "flash-down"); void p.offsetWidth; p.classList.add(f); }
    }
    if (s.change === undefined) { g.textContent = ""; g.className = "chg num hidden"; continue; }
    g.textContent = `${s.change >= 0 ? "+" : ""}${s.change.toFixed(2)}%`;
    g.className = `chg num ${s.change >= 0 ? "up" : "down"}`;
  }
}

function skeleton() {
  return `<div class="summary">${"<div class='sk' style='height:86px'></div>".repeat(4)}</div>
    <div class="grid">${"<div class='sk'></div>".repeat(6)}</div>`;
}

// ---------- Pair detail ----------
function renderDetailShell(sym) {
  $("#view").innerHTML = `<div class="page">
    <a class="back" href="#/">‹ Back</a>
    <div class="dhead" id="dhead"><span class="sym">${esc(sym)}</span></div>
    <div class="split">
      <div class="panel">
        <div class="bar" style="margin-bottom:10px"><div class="seg">${Object.keys(TF_SEC).filter((tf) => !REMOTE || REMOTE_TFS.includes(tf)).map((tf) => `<span class="chip ${tf === "M1" ? "on" : ""}" data-tf="${tf}">${tf}</span>`).join("")}</div></div>
        <div class="chartbox" id="chart"></div>
      </div>
      <div class="side dside" id="dside">
        <div class="panel"><h3>Setup</h3><div id="setup"><div class="sk" style="height:120px"></div></div></div>
        <div class="panel"><h3>Trade</h3><div id="trade"></div></div>
        <div class="panel"><h3>News · 24h</h3><div id="dnews"></div></div>
      </div>
    </div></div>`;
}

function makeChart() {
  const el = $("#chart");
  const chart = LightweightCharts.createChart(el, {
    autoSize: true,
    layout: { background: { type: "solid", color: "transparent" }, textColor: "#8b93a7", fontFamily: "Inter, system-ui, sans-serif" },
    grid: { vertLines: { color: "rgba(255,255,255,.04)" }, horzLines: { color: "rgba(255,255,255,.04)" } },
    timeScale: { timeVisible: true, secondsVisible: false, borderColor: "rgba(255,255,255,.08)", rightOffset: 8 },
    rightPriceScale: { borderColor: "rgba(255,255,255,.08)" },
    crosshair: { mode: 0, vertLine: { color: "rgba(255,255,255,.25)" }, horzLine: { color: "rgba(255,255,255,.25)" } },
  });
  const series = chart.addCandlestickSeries({
    upColor: "#22c55e", downColor: "#f43f5e", borderVisible: false, wickUpColor: "#22c55e", wickDownColor: "#f43f5e",
  });
  return { chart, series, lines: [], tf: "M1", lastTime: 0, prev4h: null, digits: null };
}

function overlays(ctx, s) {
  if (s && ctx.digits !== s.digits) {                     // price axis with the pair's decimals
    ctx.digits = s.digits;
    ctx.series.applyOptions({ priceFormat: { type: "price", precision: s.digits, minMove: Math.pow(10, -s.digits) } });
  }
  ctx.lines.forEach((l) => ctx.series.removePriceLine(l));
  ctx.lines = [];
  const add = (price, color, title, style = 2, width = 1) => {
    if (!price) return;
    ctx.lines.push(ctx.series.createPriceLine({ price, color, title, lineStyle: style, lineWidth: width, axisLabelVisible: true }));
  };
  if (ctx.prev4h) { add(ctx.prev4h.high, "#64748b", "prev 4H H", 1); add(ctx.prev4h.low, "#64748b", "prev 4H L", 1); }
  if (!s || !s.active) { ctx.series.setMarkers([]); return; }
  const bull = s.dir === 1, c = bull ? "#22c55e" : "#f43f5e";
  if (s.ob) { add(s.ob.top, "#818cf8", (s.ob.tf || "15M") + " OB", 0, 2); add(s.ob.bot, "#818cf8", "", 0, 2); }
  if (s.ob1) { add(s.ob1.p1, "#c084fc", "1M OB", 2); add(s.ob1.p2, "#c084fc", "", 2); }
  if (s.ep > 0 && s.es >= 1) { add(s.ep, "#eef0f6", "ENTRY", 0, 2); add(s.sl, "#f43f5e", "SL", 0, 2); add(s.tp, "#22c55e", "TP", 0, 2); }
  const step = TF_SEC[ctx.tf];
  const t = Math.floor(s.sweep / step) * step + IST_OFF;
  ctx.series.setMarkers(s.sweep ? [{ time: t, position: bull ? "belowBar" : "aboveBar", color: c,
    shape: bull ? "arrowUp" : "arrowDown", text: "sweep" }] : []);
}

async function loadCandles(sym, full) {
  const ctx = chartCtx;
  if (!ctx) return;
  const data = await api(`/api/candles?symbol=${encodeURIComponent(sym)}&tf=${ctx.tf}&count=${full ? 600 : 3}`);
  if (chartCtx !== ctx) return;
  const bars = data.bars.map((b) => ({ ...b, time: b.time + IST_OFF }));
  ctx.prev4h = data.prev4h;
  if (full) { ctx.series.setData(bars); ctx.chart.timeScale().scrollToRealTime(); }
  else bars.filter((b) => b.time >= ctx.lastTime).forEach((b) => ctx.series.update(b));
  if (bars.length) ctx.lastTime = bars[bars.length - 1].time;
}

function renderDetailInfo(sym) {
  const o = state.overview;
  const s = o?.symbols.find((x) => x.symbol === sym);
  if (!s) { $("#setup").innerHTML = `<div class="empty">No EA state for ${esc(sym)}.</div>`; return null; }
  const info = setupInfo(s), now = o.now;
  $("#dside").className = "side dside " + info.cls;
  $("#dhead").innerHTML = `<span class="sym">${esc(sym)}</span>${info.tag}
    <span class="price num ${flashClass("d_" + sym, s.bid)}">${px(s.bid, s.digits)}</span>
    ${s.change === undefined ? "" : `<span class="chg num ${s.change >= 0 ? "up" : "down"}">${s.change >= 0 ? "+" : ""}${s.change.toFixed(2)}%</span>`}
    <span class="small num">spread ${s.spread ?? "–"}</span>`;

  if (!s.active) {
    $("#setup").innerHTML = `<div class="small">No live setup. Waiting for a 1M close beyond the previous 4H high / low by the 4H candle opening 07:30, 11:30, 15:30 or 19:30 IST, then a valid OB (4H–3M, no 1M; R1/R2) and its first touch. After the touch: invalid if a candle of the OB's TF closes beyond the OB before the CISD → 1M CISD → all 1M OB+FVGs marked → price taps inside the FVG → candle closes beyond the OB = entry (opposite colour = move to the next OB+FVG). SL = swing, TP 1:2. TradingView FOREXCOM candles. Orders go to FundingPips only; none within ±10 min of red news.</div>`;
  } else {
    const st = Math.min(s.step, 4);
    const items = STEP_NAMES.map((n, i) => {
      const cls = i < st ? "done" : i === st ? "next" : "pending";
      const txt = i < st ? (s.lines[i] || n) : n + " – waiting";
      return `<li class="${cls}"><span class="ic">${i < st ? "✓" : i + 1}</span><span class="t">${esc(txt)}</span></li>`;
    }).join("");
    const res = s.step >= 5 ? `<li class="done"><span class="ic">${/TP/.test(s.lines[4]) ? "🏆" : "✕"}</span><span class="t">${esc(s.lines[4])}</span></li>` : "";
    $("#setup").innerHTML = `<ul class="timeline">${items}${res}</ul>
      <div class="small" style="margin-top:12px">${esc(s.sweep_text[1] || "")}</div>
      <div class="small">${s.posted ? "✓ Posted to Telegram" : "Not posted to Telegram"}</div>`;
  }

  const pos = s.positions || [], ord = s.orders || [];
  let t = "";
  pos.forEach((p) => t += `<div class="kv num"><span>Position</span><span>${p.side} ${p.volume} @ ${px(p.open, s.digits)}</span>
    <span>SL / TP</span><span>${px(p.sl, s.digits)} / ${px(p.tp, s.digits)}</span>
    <span>P/L</span><span class="${p.profit >= 0 ? "up" : "down"}" style="font-weight:700">${money(p.profit)}</span>
    <span>Opened</span><span>${fmtIST(p.time, true)} IST</span></div>`);
  ord.forEach((x) => t += `<div class="kv num" style="margin-top:10px"><span>Order</span><span>${esc(x.type)} ${x.volume} @ ${px(x.price, s.digits)}</span>
    <span>SL / TP</span><span>${px(x.sl, s.digits)} / ${px(x.tp, s.digits)}</span>
    <span>Expires</span><span>${x.expiry ? fmtIST(x.expiry, true) + " IST" : "GTC"}</span></div>`);
  if (!t && s.active && s.ep > 0 && s.es >= 1)
    t = `<div class="plan num"><div class="e"><span>${s.dir === 1 ? "Buy" : "Sell"} at</span>${px(s.ep, s.digits)}</div>
      <div class="s"><span>Stop</span>${px(s.sl, s.digits)}</div><div class="t"><span>Target</span>${px(s.tp, s.digits)}</div></div>`;
  $("#trade").innerHTML = t || `<div class="small">No position or order.</div>`;

  const news = (s.news || []).filter((n) => n.t >= now - 3600).sort((a, b) => a.t - b.t);
  $("#dnews").innerHTML = news.length
    ? `<div class="nlist" style="gap:8px">${news.map((n) => newsChip(n, now)).join("")}</div>`
    : `<div class="small">No red / orange news.</div>`;
  return s;
}

async function showDetail(sym) {
  renderDetailShell(sym);
  chartCtx = makeChart();
  const ctx = chartCtx;
  document.querySelectorAll(".chip[data-tf]").forEach((c) => c.onclick = async () => {
    document.querySelectorAll(".chip[data-tf]").forEach((x) => x.classList.toggle("on", x === c));
    ctx.tf = c.dataset.tf;
    try { await loadCandles(sym, true); } catch (e) { banner(e.message); }
    overlays(ctx, state.overview?.symbols.find((x) => x.symbol === sym));
  });
  if (state.overview) renderDetailInfo(sym);          // setup / trade / news at once, chart fills in after
  try { await loadCandles(sym, true); } catch (e) { banner(e.message); }
  every(2000, async () => {
    await loadOverview();
    if (chartCtx !== ctx) return;
    const s = renderDetailInfo(sym);
    try { await loadCandles(sym, false); } catch (e) { /* next tick */ }
    overlays(ctx, s);
  });
}

// ---------- Trades ----------
// user 15 Dec: equity curve of the paper account (area + line, drawdown dips red, start line dashed)
function curveSVG(pts, start) {
  if (!pts.length) return "";
  const P = pts.map((p, i) => [i, p[1]]);                    // one step per trade (time gaps would flatten the curve)
  if (P.length === 1) P.push([1, P[0][1]]);
  const W = 600, H = 150, pad = 8, xs = P.map((p) => p[0]), ys = P.map((p) => p[1]);
  const x0 = Math.min(...xs), x1 = Math.max(...xs) || x0 + 1;
  let y0 = Math.min(...ys, start), y1 = Math.max(...ys, start); const sp = (y1 - y0) || 1; y0 -= sp * .12; y1 += sp * .12;
  const X = (t) => pad + (t - x0) / ((x1 - x0) || 1) * (W - 2 * pad), Y = (v) => H - pad - (v - y0) / (y1 - y0) * (H - 2 * pad);
  let d = `M${X(P[0][0]).toFixed(1)},${Y(P[0][1]).toFixed(1)}`;
  for (let i = 1; i < P.length; i++) d += ` L${X(P[i][0]).toFixed(1)},${Y(P[i][1]).toFixed(1)}`;
  const up = P[P.length - 1][1] >= start, c = up ? "#22c55e" : "#f43f5e";
  const dots = P.slice(1, pts.length).map((p, i) => `<circle cx="${X(p[0]).toFixed(1)}" cy="${Y(p[1]).toFixed(1)}" r="3.5" fill="${p[1] >= P[i][1] ? "#4ade80" : "#fb7185"}"/>`).join("");
  return `<svg class="curve" viewBox="0 0 ${W} ${H}" preserveAspectRatio="none">
    <defs><linearGradient id="cg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="${c}" stop-opacity=".35"/><stop offset="1" stop-color="${c}" stop-opacity="0"/></linearGradient></defs>
    <line x1="0" x2="${W}" y1="${Y(start).toFixed(1)}" y2="${Y(start).toFixed(1)}" stroke="rgba(255,255,255,.18)" stroke-dasharray="4 5"/>
    <path d="${d} V${H} H${X(P[0][0]).toFixed(1)} Z" fill="url(#cg)"/>
    <path class="cline" d="${d}" fill="none" stroke="${c}" stroke-width="2.5" vector-effect="non-scaling-stroke"/>${dots}</svg>`;
}
// user 15 Dec: running P/L of every open paper trade - big number, R, and where price sits between SL and TP
function liveTrades(open) {
  if (!open.length) return "";
  const tot = open.reduce((a, p) => a + (p.profit || 0), 0);
  return `<div class="panel section live-tr"><h3><span class="ldot"></span>Live trades <span class="small">${open.length} open · total
    <b class="num ${tot >= 0 ? "up" : "down"}">${money(tot)}</b></span></h3>${open.map((p) => {
    const up = (p.profit || 0) >= 0, dg = p.digits ?? 5, pos = (p.pos ?? .5) * 100, ep = (p.epos ?? .33) * 100;   // server gives SL -> TP progress for both sides
    return `<a class="ltr ${up ? "w" : "l"}" href="#/s/${encodeURIComponent(p.symbol)}">
      <div class="lt-top"><b>${esc(p.symbol)}</b><span class="tag ${p.side === "BUY" ? "bull" : "bear"}">${p.side}</span>
        <span class="small num">${esc(String(p.volume).replace(" paper", ""))} lot · since ${fmtIST(p.time)}</span>
        <span class="lt-pl num ${up ? "up" : "down"}">${money(p.profit || 0)}</span></div>
      <div class="lt-mid small num"><span>Entry ${px(p.open, dg)}</span><span>Now <b>${px(p.price, dg)}</b></span>
        <span class="${up ? "up" : "down"}">${(p.R_now ?? 0) >= 0 ? "+" : ""}${(p.R_now ?? 0).toFixed(2)}R</span></div>
      <div class="lt-bar"><span class="sl">SL ${px(p.sl, dg)}</span><div class="lt-track"><i class="lt-e" style="left:${ep}%"></i>
        <i class="lt-fill ${up ? "w" : "l"}" style="left:${Math.min(ep, pos)}%;width:${Math.abs(pos - ep)}%"></i><i class="lt-now" style="left:${pos}%"></i></div>
        <span class="tp">TP ${px(p.tp, dg)}</span></div></a>`;
  }).join("")}</div>`;
}
// user 15 Dec: FundingPips-style drawdown WITH open-trade swings (worst price of every minute while trades are open)
function ddPanel(dd) {
  if (!dd) return "";
  const usedM = Math.max(0, dd.start - dd.lowest_equity), pM = usedM / dd.start * 100;
  const gauge = (lbl, used, pct, lim, sub) => {
    const f = Math.min(100, pct / lim * 100), c = f >= 80 ? "red" : f >= 50 ? "amber" : "ok";
    return `<div class="gauge ${c}"><div class="g-top"><span>${lbl}</span><b class="num">${used > 0 ? "−" : ""}$${used.toFixed(2)}</b></div>
      <div class="g-bar"><i style="width:${Math.max(1.5, f)}%"></i></div>
      <div class="g-sub"><span class="num">${pct.toFixed(2)}% of ${lim}% limit</span><span>${sub}</span></div></div>`;
  };
  return `<div class="panel section ddp"><h3>Drawdown · open trades included <span class="small">FundingPips rules</span></h3>
    ${gauge("Daily loss (today)", dd.today_loss, dd.today_loss_pct, dd.daily_limit_pct, dd.today_low_t ? `low ${fmtIST(dd.today_low_t)} IST` : "no dip")}
    ${gauge("Max loss (from start)", usedM, pM, dd.max_limit_pct, `lowest equity $${dd.lowest_equity.toLocaleString("en-US", { minimumFractionDigits: 2 })}`)}
    <div class="ddrow"><div><span>Peak → trough</span><b class="num down">${dd.max_dd ? "−$" + dd.max_dd.toFixed(2) : "$0.00"}</b><small>${dd.max_dd_t ? fmtIST(dd.max_dd_t) + " IST" : ""}</small></div>
      <div><span>Worst day</span><b class="num">${dd.worst_day ? "−$" + dd.worst_day.loss.toFixed(2) : "–"}</b><small>${dd.worst_day ? dd.worst_day.day.slice(8) + "/" + dd.worst_day.day.slice(5, 7) : ""}</small></div></div>
    ${eqSVG(dd.series, dd.start)}</div>`;
}
function eqSVG(S, start) {
  if (!S || S.length < 2) return `<div class="small" style="margin-top:8px">Equity chart appears after the first trade.</div>`;
  const W = 600, H = 140, pad = 8, n = S.length;
  let y0 = Math.min(...S.map((p) => p[2]), start), y1 = Math.max(...S.map((p) => p[1]), start); const sp = (y1 - y0) || 1; y0 -= sp * .1; y1 += sp * .1;
  const X = (i) => pad + i / (n - 1) * (W - 2 * pad), Y = (v) => H - pad - (v - y0) / (y1 - y0) * (H - 2 * pad);
  const line = S.map((p, i) => `${i ? "L" : "M"}${X(i).toFixed(1)},${Y(p[1]).toFixed(1)}`).join(" ");
  const band = line + " " + S.map((p, i) => [i, p]).reverse().map(([i, p]) => `L${X(i).toFixed(1)},${Y(p[2]).toFixed(1)}`).join(" ") + " Z";
  const lo = S.reduce((a, p, i) => p[2] < a[1] ? [i, p[2]] : a, [0, Infinity]);
  return `<svg class="curve eq" viewBox="0 0 ${W} ${H}" preserveAspectRatio="none">
    <line x1="0" x2="${W}" y1="${Y(start).toFixed(1)}" y2="${Y(start).toFixed(1)}" stroke="rgba(255,255,255,.2)" stroke-dasharray="4 5"/>
    <path d="${band}" fill="rgba(244,63,94,.22)"/>
    <path class="cline" d="${line}" fill="none" stroke="#38bdf8" stroke-width="2.2" vector-effect="non-scaling-stroke"/>
    <circle cx="${X(lo[0]).toFixed(1)}" cy="${Y(lo[1]).toFixed(1)}" r="4" fill="#fb7185"/></svg>
    <div class="eq-leg small"><span><i style="background:#38bdf8"></i>equity (close)</span><span><i style="background:rgba(244,63,94,.6)"></i>worst swing</span><span><i style="background:#fb7185;border-radius:50%"></i>lowest</span><span>– – start</span></div>`;
}
function dayBars(days) {
  const mx = Math.max(...days.map((x) => Math.abs(x.net)), 1);
  return `<div class="dbars">${days.slice(-14).map((x) => `<div class="db"><div class="db-v num ${x.net >= 0 ? "up" : "down"}">${money(x.net)}</div>
    <div class="db-bar"><i class="${x.net >= 0 ? "p" : "n"}" style="height:${Math.max(4, Math.abs(x.net) / mx * 100)}%"></i></div>
    <div class="db-d">${x.day.slice(8)}/${x.day.slice(5, 7)}</div><div class="db-t small">${x.wins}/${x.trades}</div></div>`).join("")}</div>`;
}

async function showTrades(mine = () => true) {
  $("#view").innerHTML = `<div class="page">
    <div id="tr">${"<div class='sk' style='height:90px;margin-bottom:12px'></div>".repeat(3)}</div></div>`;
  const days = 1;                             // user 15 Dec: today's trades only
  const load = async () => {
    let d;
    try { d = await api(`/api/trades?days=${days}`); } catch (e) { banner(e.message); return; }
    if (!mine() || !$("#tr")) return;
    const st = d.stats;
    const row = (t) => `<tr><td class="num">${fmtIST(t.close_time, true)}</td><td><b>${esc(t.symbol)}</b></td>
      <td><span class="tag ${t.side === "BUY" ? "bull" : "bear"}">${t.side}</span></td><td class="r num">${t.volume}</td>
      <td class="r num">${t.open}</td><td class="r num">${t.close}</td>
      <td><span class="tag ${t.reason === "TP" ? "bull" : t.reason === "SL" ? "bear" : "idle"}">${t.reason}</span></td>
      <td class="r num ${t.profit >= 0 ? "up" : "down"}" style="font-weight:700">${money(t.profit)}</td></tr>`;
    const openRows = d.open.map((p) => `<tr><td class="num">${fmtIST(p.time, true)}</td><td><b>${esc(p.symbol)}</b></td>
      <td><span class="tag ${p.side === "BUY" ? "bull" : "bear"}">${p.side}</span></td><td class="r num">${p.volume}</td>
      <td class="r num">${p.open}</td><td class="r num">${p.sl} / ${p.tp}</td>
      <td class="r num ${p.profit >= 0 ? "up" : "down"}" style="font-weight:700">${money(p.profit)}</td></tr>`).join("");
    const ordRows = d.orders.map((o) => `<tr><td class="num">${fmtIST(o.time, true)}</td><td><b>${esc(o.symbol)}</b></td><td><span class="tag info">${esc(o.type)}</span></td>
      <td class="r num">${o.volume}</td><td class="r num">${o.price}</td><td class="r num">${o.sl} / ${o.tp}</td>
      <td class="num">${o.expiry ? fmtIST(o.expiry, true) : "GTC"}</td></tr>`).join("");
    const table = (head, rows) => `<div class="tablewrap"><table><thead><tr>${head}</tr></thead><tbody>${rows}</tbody></table></div>`;
    const f = d.perf || {}, td = f.today || { net: 0, trades: 0, wins: 0 };
    const m0 = (v) => "$" + Number(v || 0).toLocaleString("en-US", { minimumFractionDigits: 2, maximumFractionDigits: 2 });
    const tile = (lbl, val, sub, cls = "") => `<div class="ptile"><div class="lbl">${lbl}</div><div class="val num ${cls}">${val}</div><div class="sub">${sub}</div></div>`;
    keepScroll($("#tr"), `
      ${liveTrades(d.open)}
      <div class="phero">
        <div class="ph-top"><div><div class="lbl">Paper account</div><div class="ph-bal num">${m0(f.balance)}</div>
          <div class="ph-sub"><span class="num ${f.net >= 0 ? "up" : "down"}">${money(f.net || 0)} (${(f.net_pct || 0) >= 0 ? "+" : ""}${(f.net_pct || 0).toFixed(2)}%)</span> since ${fmtIST(f.start_t, true).split(",")[0]} · start ${m0(f.start)}</div></div>
          <div class="ph-today ${td.net >= 0 ? "up" : "down"}"><span>Today</span><b class="num">${money(td.net)}</b><small>${td.trades} trades · ${td.wins} won</small></div></div>
        ${curveSVG(f.curve || [], f.start || 0)}
      </div>
      <div class="pgrid">
        ${d.dd ? tile("Lowest equity", m0(d.dd.lowest_equity), `open trades incl. · ${d.dd.today_low_t ? fmtIST(d.dd.today_low_t) + " IST" : "–"}`, d.dd.lowest_equity < f.start ? "down" : "")
               : tile("Max drawdown", f.max_dd ? "−" + m0(f.max_dd) : "$0.00", `${(f.max_dd_pct || 0).toFixed(2)}% closed trades`, f.max_dd ? "down" : "")}
        ${tile("Worst trade", money(f.worst || 0), `best ${money(f.best || 0)}`, (f.worst || 0) < 0 ? "down" : "")}
        <div class="ptile flex"><div class="ring" style="--p:${f.win_rate || 0}" data-v="${Math.round(f.win_rate || 0)}%"></div>
          <div><div class="lbl">Win rate</div><div class="sub">${f.wins || 0} W · ${f.losses || 0} L</div></div></div>
        ${tile("Profit factor", f.pf == null ? (f.wins ? "∞" : "–") : f.pf.toFixed(2), `total ${(f.R || 0) >= 0 ? "+" : ""}${(f.R || 0).toFixed(1)}R`)}
        ${tile("Avg win / loss", `<span class="up">${money(f.avg_win || 0)}</span>`, `loss ${money(f.avg_loss || 0)}`)}
        ${tile("Loss streak", f.max_loss_streak || 0, "max in a row", f.max_loss_streak >= 3 ? "down" : "")}
        ${tile("Commission", money(f.commission || 0), "$5 / lot FX + gold", "down")}
        ${tile("Open now", d.open.length, "paper positions")}
      </div>
      ${ddPanel(d.dd)}
      ${(f.days || []).length ? `<div class="panel section"><h3>Daily P/L</h3>${dayBars(f.days)}</div>` : ""}
      <div class="panel section"><h3>Today's trades</h3>${d.closed.length ? `<div class="tlist">${d.closed.map((t) => `
        <div class="titem ${t.profit >= 0 ? "w" : "l"} ${t.reason === "TP" ? "tp" : t.reason === "SL" ? "sl" : ""}"><div class="ti-l"><b>${esc(t.symbol)}</b><span class="tag ${t.side === "BUY" ? "bull" : "bear"}">${t.side}</span>
          <span class="small num">${fmtIST(t.open_time)} → ${fmtIST(t.close_time)}</span></div>
          <div class="ti-m small num">${px(t.open, t.digits ?? 5)} → ${px(t.close, t.digits ?? 5)} · ${esc(String(t.volume).replace(" paper", ""))} lot${t.commission ? ` · comm ${money(t.commission)}` : ""}</div>
          <div class="ti-r"><span class="tag ${t.reason === "TP" ? "bull" : t.reason === "SL" ? "bear" : "idle"}">${t.reason}${t.R != null ? ` ${t.R >= 0 ? "+" : ""}${(+t.R).toFixed(1)}R` : ""}</span>
          <b class="num ${t.profit >= 0 ? "up" : "down"}">${money(t.profit)}</b></div></div>`).join("")}</div>` : `<div class="empty">No trades closed today yet.</div>`}</div>`);
  };
  every(10000, load);
  every(5000, loadOverview);
}

// ---------- News ----------  (user 15 Dec: redesigned - next-news hero, day timeline, impact filter)
let newsFilter = "all";
function renderNews(first) {
  const o = state.overview;
  if (!o) return;
  const now = o.now, map = new Map();
  o.symbols.forEach((s) => (s.news || []).forEach((n) => {
    const k = `${n.t}|${n.cur}|${n.name}`;
    if (!map.has(k)) map.set(k, { ...n, pairs: new Set() });
    map.get(k).pairs.add(s.symbol);
  }));
  const all = [...map.values()].filter((n) => n.t >= now - 3600).sort((a, b) => a.t - b.t || b.imp - a.imp);
  const hi = all.filter((n) => n.imp === 2).length, md = all.length - hi;
  const list = all.filter((n) => newsFilter === "all" || (newsFilter === "hi" ? n.imp === 2 : n.imp === 1));
  const next = all.find((n) => n.t >= now && n.imp === 2) || all.find((n) => n.t >= now);
  const pairsHit = new Set(all.filter((n) => n.t >= now).flatMap((n) => [...n.pairs])).size;
  const day = (t) => new Intl.DateTimeFormat("en-IN", { timeZone: "Asia/Kolkata", weekday: "short", day: "numeric", month: "short" }).format(new Date(t * 1000));
  const today = day(now), tmr = day(now + 86400);
  const fp = (n) => (n.f || n.p) ? `<div class="nfp"><span>Forecast <b class="num">${esc(n.f || "–")}</b></span><span>Previous <b class="num">${esc(n.p || "–")}</b></span></div>` : "";
  const pairs = (n) => `<div class="npairs">${[...n.pairs].sort().map((p) => `<a class="pchip" href="#/s/${encodeURIComponent(p)}">${esc(p)}</a>`).join("")}</div>`;
  const hero = next ? `<div class="nhero ${next.imp === 2 ? "hi" : "md"}">
      <div class="nh-top"><span class="ncur">${esc(next.cur)}</span><span class="nimp">${next.imp === 2 ? "HIGH IMPACT" : "MEDIUM"}</span>
        <span class="spacer"></span><span class="nh-at num">${fmtIST(next.t)} IST</span></div>
      <div class="nh-name">${esc(next.name)}</div>
      <div class="nh-cd num">${until(next.t, now).replace(/^in /, "")}<small>to go</small></div>
      ${fp(next)}${pairs(next)}</div>` : `<div class="nhero calm"><div class="nh-name">No red / orange news in the next 24 hours</div><div class="small">All pairs clear ✨</div></div>`;
  let lastDay = "", items = "";
  for (const n of list) {
    const d = day(n.t);
    if (d !== lastDay) { items += `<div class="nday">${d === today ? "Today" : d === tmr ? "Tomorrow" : d}<span>${d}</span></div>`; lastDay = d; }
    const past = n.t < now, soon = !past && n.t - now < 1800;
    items += `<div class="nrow ${n.imp === 2 ? "hi" : "md"} ${past ? "past" : ""} ${soon ? "soon" : ""}">
      <div class="ntime num">${fmtIST(n.t)}</div><div class="ndot"></div>
      <div class="ncard"><div class="nc-top"><span class="ncur">${esc(n.cur)}</span><span class="nc-name">${esc(n.name)}</span>
          <span class="cd ${soon ? "soon" : ""}">${past ? "done" : until(n.t, now)}</span></div>
        ${fp(n)}${pairs(n)}</div></div>`;
  }
  const chip = (k, t, c) => `<span class="chip ${newsFilter === k ? "on" : ""}" data-nf="${k}">${t}<b>${c}</b></span>`;
  keepScroll($("#view"), `<div class="${first ? "page" : ""} newspage">
    ${hero}
    <div class="nstats"><div><b class="num">${hi}</b><span>🔴 High</span></div><div><b class="num">${md}</b><span>🟠 Medium</span></div>
      <div><b class="num">${pairsHit}</b><span>Pairs hit</span></div><div><b class="num">${fmtIST(now)}</b><span>IST now</span></div></div>
    <div class="bar"><div class="seg">${chip("all", "All", all.length)}${chip("hi", "High", hi)}${chip("md", "Medium", md)}</div></div>
    ${items ? `<div class="ntl">${items}</div>` : `<div class="empty">Nothing in this filter.</div>`}
    <div class="small" style="text-align:center;margin:14px 0 6px">ForexFactory calendar · watched pairs · next 24 h</div></div>`);
  $("#view").onclick = (e) => { const c = e.target.closest("[data-nf]"); if (c) { newsFilter = c.dataset.nf; renderNews(false); } };
}

// ---------- Desk (laptop command centre) ----------  user 16 Dec: "nallah dashboard podu ... phone la irukka yella details"
const DESK = window.matchMedia("(min-width: 1000px)").matches;   // user 16 Dec: Desk on laptop / desktop only, not on the phone
const finished = (s) => s.active && s.step >= 5;
const liveSetup = (s) => s.active && !s.stale && s.step < 5;
function resultOf(s) {
  const t = s.lines?.[4] || "";
  const k = /TP/.test(t) && !/INVALID|Cancel/i.test(t) ? "tp" : /SL\b/.test(t) && !/INVALID|Cancel/i.test(t) ? "sl" : /INVALID/i.test(t) ? "inv" : /Cancel/i.test(t) ? "can" : /EXPIRED/i.test(t) ? "exp" : "done";
  const lbl = { tp: "TP 🏆", sl: "SL", inv: "INVALID", can: "CANCELLED", exp: "EXPIRED", done: "DONE" }[k];
  return { k, lbl, t };
}
const dayTag = (s) => s.day_news === 2 ? `<span class="dn hi" title="red news today – no trade">🔴 red day</span>` : s.day_news === 1 ? `<span class="dn md" title="orange news today">🟠</span>` : "";
const chgHTML = (s) => s.change === undefined ? "" : `<span class="num ${s.change >= 0 ? "up" : "down"}">${s.change >= 0 ? "+" : ""}${s.change.toFixed(2)}%</span>`;

function deskSetup(s, now) {
  const bull = s.dir === 1, st = Math.min(s.step, 4), nn = nextNews(s, now);
  const lines = (s.lines || []).slice(0, 4).filter(Boolean);
  const plan = s.ep > 0 && s.es >= 1 ? `<div class="plan num"><div class="e"><span>${bull ? "Buy" : "Sell"}</span>${px(s.ep, s.digits)}</div><div class="s"><span>Stop</span>${px(s.sl, s.digits)}</div><div class="t"><span>Target</span>${px(s.tp, s.digits)}</div></div>` : "";
  return `<a class="dsu ${bull ? "b" : "s"} ${s.day_news === 2 ? "redday" : ""}" href="#/s/${encodeURIComponent(s.symbol)}">
    <div class="dsu-h"><b class="sym">${esc(s.symbol)}</b><span class="tag ${bull ? "bull" : "bear"}"><span class="live"></span>${bull ? "BUY" : "SELL"}</span>${dayTag(s)}
      <span class="spacer"></span><span class="num">${px(s.bid, s.digits)}</span>${chgHTML(s)}</div>
    <div class="trk">${tracker(st)}<span class="stage">${st >= 4 ? "In trade" : "Next: " + STEP_NAMES[st].split(" (")[0]}</span></div>
    <ul class="dsu-l">${lines.map((l, i) => `<li class="${i < st ? "ok" : ""}"><span>${i < st ? "✓" : i + 1}</span>${esc(l)}</li>`).join("")}</ul>
    ${plan}
    <div class="dsu-f small"><span>${s.posted ? "✓ Telegram posted" : "not on Telegram"}</span>${s.ob ? `<span class="num">OB ${esc(s.ob.tf)} ${px(s.ob.bot, s.digits)} – ${px(s.ob.top, s.digits)}</span>` : ""}
      ${nn ? `<span class="${nn.imp === 2 ? "down" : "warn"}">${nn.imp === 2 ? "🔴" : "🟠"} ${esc(nn.cur)} ${fmtIST(nn.t)} (${until(nn.t, now)})</span>` : ""}</div></a>`;
}

function deskPairs(list, now) {
  const rows = list.map((s) => {
    const nn = nextNews(s, now);
    let st;
    if (s.stale) st = `<span class="tag warn">EA OFF</span>`;
    else if (liveSetup(s)) st = `<span class="tag ${s.dir === 1 ? "bull" : "bear"}">${s.dir === 1 ? "BUY" : "SELL"} · step ${Math.min(s.step, 4) + 1}/4</span>`;
    else if (finished(s)) { const r = resultOf(s); st = `<span class="rs ${r.k}">${r.lbl}</span>`; }
    else st = `<span class="small">waiting</span>`;
    const pos = (s.positions || [])[0];
    return `<tr data-sym="${esc(s.symbol)}" class="${s.day_news === 2 ? "redday" : ""}"><td><a href="#/s/${encodeURIComponent(s.symbol)}"><b>${esc(s.symbol)}</b></a></td>
      <td class="r num">${px(s.bid, s.digits)}</td><td class="r">${chgHTML(s)}</td><td class="r num small">${s.spread ?? "–"}</td>
      <td>${st}${pos ? ` <span class="tag info">${pos.side} ${money(pos.profit)}</span>` : ""}</td>
      <td>${s.day_news === 2 ? `<span class="dn hi">🔴 red – no trade</span>` : s.day_news === 1 ? `<span class="dn md">🟠 orange</span>` : `<span class="small">clear</span>`}</td>
      <td class="small">${nn ? `${nn.imp === 2 ? "🔴" : "🟠"} ${esc(nn.cur)} ${esc(nn.name)} · <span class="num">${fmtIST(nn.t)}</span> ${until(nn.t, now)}` : ""}</td></tr>`;
  }).join("");
  return `<div class="tablewrap"><table class="ptab"><thead><tr><th>Pair</th><th class="r">Price</th><th class="r">Chg</th><th class="r">Spr</th><th>Status</th><th>Today</th><th>Next news</th></tr></thead><tbody>${rows}</tbody></table></div>`;
}

function deskNews(o) {
  const now = o.now, map = new Map();
  o.symbols.forEach((s) => (s.news || []).forEach((n) => {
    const k = `${n.t}|${n.cur}|${n.name}`;
    if (!map.has(k)) map.set(k, { ...n, pairs: new Set() });
    map.get(k).pairs.add(s.symbol);
  }));
  const all = [...map.values()].filter((n) => n.t >= now - 3600).sort((a, b) => a.t - b.t || b.imp - a.imp);
  if (!all.length) return `<div class="empty">No red / orange news in the next 24 h ✨</div>`;
  return `<div class="dnews">${all.map((n) => {
    const past = n.t < now, soon = !past && n.t - now < 1800;
    return `<div class="dnr ${n.imp === 2 ? "hi" : "md"} ${past ? "past" : ""} ${soon ? "soon" : ""}">
      <div class="dnr-t num">${fmtIST(n.t)}<small>${past ? "done" : until(n.t, now)}</small></div>
      <div class="dnr-b"><div><span class="ncur">${esc(n.cur)}</span> ${esc(n.name)}</div>
        ${n.f || n.p ? `<div class="small num">F ${esc(n.f || "–")} · P ${esc(n.p || "–")}</div>` : ""}
        <div class="small">${[...n.pairs].sort().join(" · ")}</div></div></div>`;
  }).join("")}</div>`;
}

function renderDesk(tr) {
  const o = state.overview;
  if (!o || !$("#dk")) return;
  const now = o.now, a = o.account;
  const live = o.symbols.filter(liveSetup).sort((x, y) => (x.day_news === 2) - (y.day_news === 2) || y.step - x.step);
  const done = o.symbols.filter(finished);
  const f = tr?.perf || {}, td = f.today || { net: 0, trades: 0, wins: 0 }, dd = tr?.dd;
  const m0 = (v) => "$" + Number(v || 0).toLocaleString("en-US", { minimumFractionDigits: 2, maximumFractionDigits: 2 });
  const nx = o.symbols.flatMap((s) => s.news || []).filter((n) => n.t >= now).sort((p, q) => p.t - q.t)[0];
  const red = o.symbols.filter((s) => s.day_news === 2).length;
  const k = (lbl, val, sub, cls = "") => `<div class="kpi"><div class="lbl">${lbl}</div><div class="val num ${cls}">${val}</div><div class="sub">${sub}</div></div>`;
  setHTML($("#dk-k"), [
    k("Paper balance", m0(f.balance), `${money(f.net || 0)} (${(f.net_pct || 0).toFixed(2)}%) since start`, (f.net || 0) >= 0 ? "" : "down"),
    k("Today", money(td.net), `${td.trades} trades · ${td.wins} won`, td.net >= 0 ? "up" : "down"),
    k("Win rate", `${Math.round(f.win_rate || 0)}%`, `${f.wins || 0} W · ${f.losses || 0} L · ${(f.R || 0) >= 0 ? "+" : ""}${(f.R || 0).toFixed(1)}R`),
    k("Daily loss used", dd ? `${dd.today_loss_pct.toFixed(2)}%` : "–", dd ? `of ${dd.daily_limit_pct}% · max DD ${dd.max_dd_pct.toFixed(2)}%` : "", dd && dd.today_loss_pct >= 2.5 ? "down" : ""),
    k("Live setups", live.length, `${live.filter((s) => s.dir === 1).length} buy · ${live.filter((s) => s.dir !== 1).length} sell · ${done.length} finished`),
    k("Open trades", tr ? tr.open.length : "–", tr && tr.open.length ? money(tr.open.reduce((x, p) => x + (p.profit || 0), 0)) : "paper", ""),
    k("Next news", nx ? until(nx.t, now).replace(/^in /, "") : "–", nx ? `${nx.imp === 2 ? "🔴" : "🟠"} ${esc(nx.cur)} ${esc(nx.name)}` : "none in 24 h"),
    k("Red-news pairs", red, `no trade today · ${o.symbols.length - red} tradable`, red ? "down" : ""),
  ].join(""));
  setHTML($("#dk-live"), live.length ? live.map((s) => deskSetup(s, now)).join("") : `<div class="empty">No live setup right now – waiting for a 4H sweep (07:30 / 11:30 / 15:30 / 19:30 IST).</div>`);
  setHTML($("#dk-done"), done.length ? done.map((s) => { const r = resultOf(s); return `<a class="dd-r" href="#/s/${encodeURIComponent(s.symbol)}"><b>${esc(s.symbol)}</b><span class="tag ${s.dir === 1 ? "bull" : "bear"}">${s.dir === 1 ? "BUY" : "SELL"}</span><span class="rs ${r.k}">${r.lbl}</span><span class="small">${esc(r.t.replace(/^(INVALID|Cancelled):\s*/i, ""))}</span></a>`; }).join("") : `<div class="small">None yet.</div>`);
  const rank = (s) => (s.positions?.length ? 1e4 : 0) + (liveSetup(s) ? 1e3 + s.step : 0) + (finished(s) ? 100 : 0) - (s.day_news === 2 ? 1e5 : 0);
  keepScroll($("#dk-pairs"), deskPairs([...o.symbols].sort((x, y) => rank(y) - rank(x) || x.symbol.localeCompare(y.symbol)), now));
  setHTML($("#dk-news"), deskNews(o));
  $("#dk-clock").textContent = `${fmtIST(now, true)} IST · ${a ? (a.demo ? "DEMO " : "") + "equity $" + a.equity.toLocaleString("en-US", { maximumFractionDigits: 0 }) : ""}`;
  if (tr) {
    setHTML($("#dk-open"), tr.open.length ? liveTrades(tr.open) : `<div class="panel"><h3>Live trades</h3><div class="small">No open paper trade.</div></div>`);
    setHTML($("#dk-acct"), `<div class="phero">
        <div class="ph-top"><div><div class="lbl">Paper account · start ${m0(f.start)}</div><div class="ph-bal num">${m0(f.balance)}</div>
          <div class="ph-sub">PF ${f.pf == null ? "–" : f.pf.toFixed(2)} · avg win ${money(f.avg_win || 0)} · avg loss ${money(f.avg_loss || 0)} · comm ${money(f.commission || 0)}</div></div>
          <div class="ph-today ${td.net >= 0 ? "up" : "down"}"><span>Today</span><b class="num">${money(td.net)}</b><small>${td.trades} trades</small></div></div>
        ${curveSVG(f.curve || [], f.start || 0)}</div>
      ${(f.days || []).length ? `<div class="panel section"><h3>Daily P/L</h3>${dayBars(f.days)}</div>` : ""}
      ${ddPanel(dd)}`);
    setHTML($("#dk-today"), tr.closed.length ? `<div class="tlist">${tr.closed.map((t) => `
        <div class="titem ${t.profit >= 0 ? "w" : "l"}"><div class="ti-l"><b>${esc(t.symbol)}</b><span class="tag ${t.side === "BUY" ? "bull" : "bear"}">${t.side}</span>
          <span class="small num">${fmtIST(t.open_time)} → ${fmtIST(t.close_time)}</span></div>
          <div class="ti-r"><span class="tag ${t.reason === "TP" ? "bull" : t.reason === "SL" ? "bear" : "idle"}">${t.reason}${t.R != null ? ` ${t.R >= 0 ? "+" : ""}${(+t.R).toFixed(1)}R` : ""}</span>
          <b class="num ${t.profit >= 0 ? "up" : "down"}">${money(t.profit)}</b></div></div>`).join("")}</div>` : `<div class="small">No trade closed today.</div>`);
  }
}

function showDesk(mine) {
  $("#view").innerHTML = `<div class="page desk" id="dk">
    <div class="dk-top"><h2>Command desk</h2><span class="spacer"></span><span class="clock num" id="dk-clock"></span></div>
    <div class="kpis" id="dk-k">${"<div class='sk' style='height:78px'></div>".repeat(8)}</div>
    <div class="dk-cols">
      <section class="dk-c1">
        <div class="panel"><h3><span class="ldot"></span>Live setups</h3><div class="dsus" id="dk-live"></div></div>
        <div class="panel"><h3>Finished setups (24 h)</h3><div id="dk-done"></div></div>
        <div class="panel"><h3>All pairs <span class="small">red news day = bottom, no trade</span></h3><div id="dk-pairs"></div></div>
      </section>
      <section class="dk-c2">
        <div id="dk-open"></div>
        <div id="dk-acct"><div class="sk" style="height:220px"></div></div>
        <div class="panel"><h3>Today's trades</h3><div id="dk-today"></div></div>
      </section>
      <section class="dk-c3">
        <div class="panel sticky"><h3>News · 24 h</h3><div id="dk-news"></div></div>
      </section>
    </div></div>`;
  let tr = null;
  if (state.overview) renderDesk(tr);
  every(2000, async () => { await loadOverview(); if (mine()) renderDesk(tr); });
  every(10000, async () => { try { tr = await api("/api/trades?days=1"); } catch (e) { return; } if (mine()) renderDesk(tr); });
}

// ---------- router ----------
function route() {
  stopTimers();
  const g = ++routeGen, mine = () => g === routeGen;
  if (chartCtx) { chartCtx.chart.remove(); chartCtx = null; }
  window.scrollTo({ top: 0 });
  $("#view")._h = null; $("#view").onclick = null;   // new page: keepScroll must not skip its first paint
  const h = location.hash || "#/";
  const nav = h.startsWith("#/trades") ? "trades" : h.startsWith("#/news") ? "news" : h.startsWith("#/pairs") || !DESK ? "dash" : "desk";
  document.querySelectorAll(".tabs a").forEach((a) => a.classList.toggle("on", a.dataset.nav === nav && !h.startsWith("#/s/")));
  document.body.classList.toggle("wide", DESK && (nav === "desk" || nav === "dash") && !h.startsWith("#/s/"));
  if (h.startsWith("#/s/")) return showDetail(decodeURIComponent(h.slice(4)));
  if (nav === "desk") return showDesk(mine);
  if (nav === "trades") return showTrades(mine);
  if (nav === "news") {
    let first = true;
    $("#view").innerHTML = `<div class="nlist">${"<div class='sk' style='height:62px'></div>".repeat(5)}</div>`;
    return every(10000, async () => { await loadOverview(); if (!mine()) return; renderNews(first); first = false; });
  }
  dashRendered = false;
  if (state.overview) renderDash(); else $("#view").innerHTML = skeleton();   // cached data first, live data replaces it
  every(2000, async () => { await loadOverview(); if (mine()) renderDash(); });
}
if (DESK) {   // laptop: Desk tab first, the card grid moves to #/pairs
  const t = $("#tabs"), p = t.querySelector('[data-nav="dash"]');
  p.setAttribute("href", "#/pairs");
  p.insertAdjacentHTML("beforebegin", `<a href="#/" data-nav="desk"><svg viewBox="0 0 24 24"><rect x="3" y="4" width="18" height="12" rx="2"/><path d="M8 20h8M12 16v4"/></svg><span>Desk</span></a>`);
}
window.addEventListener("hashchange", route);
route();

// installable app (Chrome needs a service worker; works on https or localhost)
if ("serviceWorker" in navigator && window.isSecureContext) {
  const hadSW = !!navigator.serviceWorker.controller;   // user 16 Dec: a new version takes over -> reload once (no stale old page)
  navigator.serviceWorker.addEventListener("controllerchange", () => { if (hadSW && !window.__swReload) { window.__swReload = 1; location.reload(); } });
  navigator.serviceWorker.register("sw.js", { updateViaCache: "none" }).then((r) => r.update()).catch(() => {});
}

// ---------- phone push alerts (bell in the header) ----------
function toast(msg) {
  let t = $("#toast");
  if (!t) { t = document.createElement("div"); t.id = "toast"; document.body.appendChild(t); }
  t.textContent = msg; t.classList.add("show");
  clearTimeout(t._h); t._h = setTimeout(() => t.classList.remove("show"), 4000);
}
function b64u(s) {
  s = s.replace(/-/g, "+").replace(/_/g, "/");
  return Uint8Array.from(atob(s + "===".slice((s.length + 3) % 4)), (c) => c.charCodeAt(0));
}
async function relayPost(body) {
  return (await fetch(relay.u, { method: "POST", body: JSON.stringify(body), credentials: "omit", cache: "no-store" })).json();
}
async function bellState() {
  const reg = await navigator.serviceWorker.ready, sub = await reg.pushManager.getSubscription();
  const on = !!sub && Notification.permission === "granted";
  $("#bell").classList.toggle("on", on);
  $("#bell").setAttribute("aria-label", on ? "Alerts on" : "Turn alerts on");
  return on ? sub : null;
}
async function toggleBell() {
  const b = $("#bell");
  if (b.classList.contains("busy")) return;
  b.classList.add("busy");
  try {
    const reg = await navigator.serviceWorker.ready;
    let sub = await reg.pushManager.getSubscription();
    if (sub && Notification.permission === "granted") {
      await relayPost({ view: relay.k, unsub: sub.endpoint });
      await sub.unsubscribe();
      toast("Alerts off");
    } else {
      if (!relay) throw new Error("Scan the QR code from the laptop first.");
      if (await Notification.requestPermission() !== "granted") throw new Error("Notifications are blocked – allow them in Chrome ⋮ › Settings › Site settings.");
      const s = await loadSnap();
      if (!s.vapid) throw new Error("Laptop has not shared the alert key yet – try again in a minute.");
      sub = sub || await reg.pushManager.subscribe({ userVisibleOnly: true, applicationServerKey: b64u(s.vapid) });
      const j = await relayPost({ view: relay.k, sub: sub.toJSON() });
      if (!j.ok) throw new Error("Could not register: " + j.error);
      toast("Alerts on ✅ – a test alert arrives within a minute");
    }
  } catch (e) { toast(e.message); }
  b.classList.remove("busy");
  bellState().catch(() => {});
}
if (REMOTE && "PushManager" in window && "Notification" in window && "serviceWorker" in navigator) {
  const b = document.createElement("button");
  b.id = "bell"; b.className = "bell"; b.type = "button";
  b.innerHTML = `<svg viewBox="0 0 24 24"><path d="M12 22a2 2 0 0 0 2-2h-4a2 2 0 0 0 2 2z"/><path d="M18 16V11a6 6 0 1 0-12 0v5l-2 2h16z"/></svg>`;
  b.onclick = toggleBell;
  $("#acct").before(b);
  // keep the relay's copy of this phone's subscription fresh (once per launch)
  bellState().then((sub) => { if (sub && relay) relayPost({ view: relay.k, sub: sub.toJSON() }).catch(() => {}); }).catch(() => {});
}
