// SMC Desk - read-only dashboard. Talks only to the local server (/api/...).
const IST_OFF = 19800;                       // chart axis shows IST
const STEP_NAMES = ["4H sweep", "OB touch", "5M close", "1M entry"];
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
  return { cls: bull ? "bull" : "bear", tag: `<span class="tag ${bull ? "bull" : "bear"}"><span class="live"></span>${bull ? "BULLISH" : "BEARISH"}</span>` };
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
    <span class="txt">${esc(n.cur)} ${esc(n.name)}</span><span class="when num">${fmtIST(n.t)} · ${until(n.t, now)}</span></div>`;
}

// compact card: one line for idle pairs, three for live setups; border colour = upcoming news (red / orange)
function card(s, now, i, enter) {
  const info = setupInfo(s);
  const step = s.active ? Math.min(s.step, 4) : 0;
  const nn = nextNews(s, now);
  const news = nn && nn.t - now < 6 * 3600 ? nn : null;
  const ncls = news ? (news.imp === 2 ? "n-hi" : "n-md") : "";
  let body = "";
  if (s.active) {
    const stage = s.step >= 5 ? "Done" : step >= 4 ? "Entry placed" : `Next: ${STEP_NAMES[step]}`;
    body += `<div class="trk">${tracker(step)}<span class="stage">${stage}</span></div>
      <div class="meta"><span>Sweep <b class="num">${fmtIST(s.sweep + 60)}</b></span><span>Level <b class="num">${px(s.level, s.digits)}</b></span></div>`;
    if (s.ep > 0 && s.es >= 1)
      body += `<div class="plan num"><div class="e"><span>Entry</span>${px(s.ep, s.digits)}</div><div class="s"><span>Stop</span>${px(s.sl, s.digits)}</div><div class="t"><span>Target</span>${px(s.tp, s.digits)}</div></div>`;
  }
  const pos = (s.positions || [])[0], ord = (s.orders || [])[0];
  let trade = "";
  if (pos) trade = `<span class="tag info">${pos.side} ${pos.volume}</span><span class="num ${pos.profit >= 0 ? "up" : "down"}" style="margin-left:auto;font-weight:700">${money(pos.profit)}</span>`;
  else if (ord) trade = `<span class="tag info">${esc(ord.type)}</span><span class="small num" style="margin-left:auto">@ ${px(ord.price, s.digits)}</span>`;
  else if (s.step >= 5 && s.active) trade = `<span class="small">${/TP/.test(s.lines[4]) ? "🏆" : "❌"} ${esc(s.lines[4])}</span>`;
  // price + change are filled in by livePrices(), so a tick does not rebuild the card
  return `<a class="card ${info.cls} ${ncls} ${enter ? "enter" : ""}" style="--i:${i}" data-sym="${esc(s.symbol)}" href="#/s/${encodeURIComponent(s.symbol)}">
    <div class="chead"><span class="sym">${esc(s.symbol)}</span>${info.tag}
      <span class="right"><span class="price num"></span><span class="chg num"></span></span></div>
    ${body}
    ${trade ? `<div class="row">${trade}</div>` : ""}
    ${news ? newsChip(news, now) : ""}
  </a>`;
}

function summary(o) {
  const now = o.now;
  const active = o.symbols.filter((s) => s.active);
  const pos = o.symbols.flatMap((s) => s.positions || []);
  const ords = o.symbols.flatMap((s) => s.orders || []);
  const pl = pos.reduce((a, p) => a + p.profit, 0);
  const news = o.symbols.flatMap((s) => (s.news || []).map((n) => ({ ...n }))).filter((n) => n.t >= now).sort((a, b) => a.t - b.t)[0];
  const a = o.account;
  return `<div class="summary">
    <div class="tile"><div class="lbl">Equity</div><div class="val num">${a ? "$" + a.equity.toLocaleString("en-US", { maximumFractionDigits: 0 }) : "–"}</div>
      <div class="sub">Balance ${a ? "$" + a.balance.toFixed(2) : "–"}</div></div>
    <div class="tile"><div class="lbl">Live setups</div><div class="val num">${active.length}<span class="small"> / ${o.symbols.length}</span></div>
      <div class="sub">${active.filter((s) => s.dir === 1).length} bullish · ${active.filter((s) => s.dir !== 1).length} bearish</div></div>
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
    + (s.active && s.step < 5 ? 100 + s.step * 20 : 0) + (isNews(s) ? 5 : 0);
  const isNews = (s) => { const n = nextNews(s, now); return n && n.t - now < 3600; };
  list.sort((a, b) => rank(b) - rank(a) || a.symbol.localeCompare(b.symbol));
  const isTrade = (s) => s.positions?.length || s.orders?.length;
  if (state.filter === "active") list = list.filter((s) => s.active);
  if (state.filter === "trades") list = list.filter(isTrade);
  if (state.filter === "news") list = list.filter(isNews);
  const count = (f) => o.symbols.filter(f).length;
  const chips = [
    ["all", "All", o.symbols.length], ["active", "Setups", count((s) => s.active)],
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
    <a class="back" href="#/">‹ All pairs</a>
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
  if (s.ob) { add(s.ob.top, "#818cf8", "15M OB", 0, 2); add(s.ob.bot, "#818cf8", "", 0, 2); }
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
    $("#setup").innerHTML = `<div class="small">No live setup. Waiting for a 1M close beyond the previous 4H high / low.</div>`;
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
async function showTrades() {
  $("#view").innerHTML = `<div class="page"><div class="bar"><div class="seg">${(REMOTE ? [30] : [7, 30, 90]).map((d) => `<span class="chip" data-d="${d}">${d} days</span>`).join("")}</div></div>
    <div id="tr">${"<div class='sk' style='height:90px;margin-bottom:12px'></div>".repeat(3)}</div></div>`;
  let days = 30;
  const load = async () => {
    document.querySelectorAll(".chip[data-d]").forEach((c) => c.classList.toggle("on", +c.dataset.d === days));
    let d;
    try { d = await api(`/api/trades?days=${days}`); } catch (e) { banner(e.message); return; }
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
    $("#tr").innerHTML = `
      <div class="stats">
        <div class="tile"><div class="lbl">Net P/L</div><div class="val num ${st.net >= 0 ? "up" : "down"}">${money(st.net)}</div><div class="sub">last ${days} days</div></div>
        <div class="tile flex"><div class="ring" style="--p:${st.win_rate}" data-v="${Math.round(st.win_rate)}%"></div>
          <div><div class="lbl">Win rate</div><div class="sub">${st.wins} wins · ${st.losses} losses</div></div></div>
        <div class="tile"><div class="lbl">Trades</div><div class="val num">${st.trades}</div><div class="sub">closed</div></div>
        <div class="tile"><div class="lbl">Open now</div><div class="val num">${d.open.length}</div><div class="sub">${d.orders.length} pending orders</div></div>
      </div>
      <div class="panel section"><h3>Open positions</h3>${openRows ? table(`<th>Opened IST</th><th>Pair</th><th>Side</th><th class="r">Lots</th><th class="r">Entry</th><th class="r">SL / TP</th><th class="r">P/L</th>`, openRows) : `<div class="empty">No open positions</div>`}</div>
      <div class="panel section"><h3>Pending orders</h3>${ordRows ? table(`<th>Placed IST</th><th>Pair</th><th>Type</th><th class="r">Lots</th><th class="r">Price</th><th class="r">SL / TP</th><th>Expires IST</th>`, ordRows) : `<div class="empty">No pending orders</div>`}</div>
      <div class="panel section"><h3>By pair</h3>${d.per_symbol.length ? table(`<th>Pair</th><th class="r">Trades</th><th>Win rate</th><th class="r">Net</th>`,
        d.per_symbol.map((p) => { const wr = Math.round(p.wins / p.trades * 100); return `<tr><td><b>${esc(p.symbol)}</b></td><td class="r num">${p.trades}</td>
          <td><div class="row" style="flex-wrap:nowrap"><div class="bar-mini" style="flex:1"><i style="width:${wr}%"></i></div><span class="num small">${wr}%</span></div></td>
          <td class="r num ${p.net >= 0 ? "up" : "down"}" style="font-weight:700">${money(p.net)}</td></tr>`; }).join("")) : `<div class="empty">No closed trades.</div>`}</div>
      <div class="panel section"><h3>Closed trades</h3>${d.closed.length ? table(`<th>Closed IST</th><th>Pair</th><th>Side</th><th class="r">Lots</th><th class="r">Entry</th><th class="r">Exit</th><th>By</th><th class="r">P/L</th>`, d.closed.map(row).join("")) : `<div class="empty">No closed trades.</div>`}</div>`;
  };
  document.querySelectorAll(".chip[data-d]").forEach((c) => c.onclick = () => { days = +c.dataset.d; load(); });
  every(10000, load);
  every(5000, loadOverview);
}

// ---------- News ----------
function renderNews(first) {
  const o = state.overview;
  if (!o) return;
  const now = o.now, map = new Map();
  o.symbols.forEach((s) => (s.news || []).forEach((n) => {
    const k = `${n.t}|${n.cur}|${n.name}`;
    if (!map.has(k)) map.set(k, { ...n, pairs: new Set() });
    map.get(k).pairs.add(s.symbol);
  }));
  const list = [...map.values()].filter((n) => n.t >= now - 3600).sort((a, b) => a.t - b.t);
  $("#view").innerHTML = `<div class="${first ? "page" : ""}">
    <div class="bar"><span class="small">Red / orange news for the watched pairs · next 24 h · MT5 calendar</span>
      <span class="spacer"></span><span class="clock num">${fmtIST(now, true)} IST</span></div>
    ${list.length ? `<div class="nlist">${list.map((n) => {
      const soon = n.t >= now && n.t - now < 1800;
      return `<div class="nitem ${n.t < now ? "past" : ""}">
        <div class="tm">${fmtIST(n.t)}<small>${fmtIST(n.t, true).split(",")[0]}</small></div>
        <div style="min-width:0"><div class="row" style="flex-wrap:nowrap"><span class="tag ${n.imp === 2 ? "bear" : "warn"}">${n.imp === 2 ? "HIGH" : "MED"}</span>
          <span class="nm">${esc(n.cur)} · ${esc(n.name)}</span></div>
          <div class="pairs">${[...n.pairs].map(esc).join(" · ")}</div></div>
        <span class="cd ${soon ? "soon" : ""}">${until(n.t, now)}</span></div>`;
    }).join("")}</div>` : `<div class="empty">No red / orange news in the next 24 hours.</div>`}</div>`;
}

// ---------- router ----------
function route() {
  stopTimers();
  if (chartCtx) { chartCtx.chart.remove(); chartCtx = null; }
  window.scrollTo({ top: 0 });
  const h = location.hash || "#/";
  const nav = h.startsWith("#/trades") ? "trades" : h.startsWith("#/news") ? "news" : "dash";
  document.querySelectorAll(".tabs a").forEach((a) => a.classList.toggle("on", a.dataset.nav === nav && !h.startsWith("#/s/")));
  if (h.startsWith("#/s/")) return showDetail(decodeURIComponent(h.slice(4)));
  if (nav === "trades") return showTrades();
  if (nav === "news") {
    let first = true;
    $("#view").innerHTML = `<div class="nlist">${"<div class='sk' style='height:62px'></div>".repeat(5)}</div>`;
    return every(10000, async () => { await loadOverview(); renderNews(first); first = false; });
  }
  dashRendered = false;
  if (state.overview) renderDash(); else $("#view").innerHTML = skeleton();   // cached data first, live data replaces it
  every(2000, async () => { await loadOverview(); renderDash(); });
}
window.addEventListener("hashchange", route);
route();

// installable app (Chrome needs a service worker; works on https or localhost)
if ("serviceWorker" in navigator && window.isSecureContext) navigator.serviceWorker.register("sw.js").catch(() => {});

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
