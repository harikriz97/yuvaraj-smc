// SMC Desk - read-only dashboard. Talks only to the local server (/api/...).
const IST_OFF = 19800;                       // chart axis shows IST
const STEP_NAMES = ["4H sweep", "OB touch", "5M close", "1M entry"];
const TF_SEC = { M1: 60, M5: 300, M15: 900, H1: 3600, H4: 14400 };

let state = { overview: null, filter: "all" };
let timers = [];
let chartCtx = null;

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
  if (m < 0) return `${-m} min ago`;
  if (m < 60) return `in ${m} min`;
  return `in ${Math.floor(m / 60)}h ${m % 60}m`;
};
async function api(path) {
  const r = await fetch(path, { cache: "no-store" });
  if (!r.ok) throw new Error((await r.text()) || r.statusText);
  return r.json();
}
function every(ms, fn) { fn(); timers.push(setInterval(fn, ms)); }
function stopTimers() { timers.forEach(clearInterval); timers = []; }
function banner(msg) { const b = $("#banner"); b.textContent = msg || ""; b.classList.toggle("hidden", !msg); }

async function loadOverview() {
  try {
    state.overview = await api("/api/overview");
    const age = state.overview.mt5_age;
    banner(age === null ? "Connecting to MT5…" : age > 20 ? `MT5 is slow to answer – account / positions are ${Math.round(age)}s old` : "");
    const a = state.overview.account;
    if (a) $("#acct").innerHTML =
      `${a.demo ? "DEMO" : "<b style='color:var(--red)'>REAL</b>"} ${a.login} · Bal <b class="num">$${a.balance.toFixed(2)}</b> · Eq <b class="num">$${a.equity.toFixed(2)}</b>`;
  } catch (e) {
    banner("Cannot reach MT5 / server: " + e.message);
  }
  return state.overview;
}

// ---------- Pairs dashboard ----------
function setupInfo(s) {
  const bull = s.dir === 1;
  if (s.stale) return { cls: "idle", tag: `<span class="tag warn">EA OFF</span>` };
  if (!s.active) return { cls: "idle", tag: `<span class="tag idle">NO SETUP</span>` };
  return { cls: bull ? "bull" : "bear", tag: `<span class="tag ${bull ? "bull" : "bear"}">${bull ? "BULLISH" : "BEARISH"}</span>` };
}

function nextNews(s, now) {
  return (s.news || []).filter((n) => n.t >= now - 300).sort((a, b) => a.t - b.t)[0];
}

function card(s, now) {
  const info = setupInfo(s);
  const side = s.dir === 1 ? "bull" : "bear";
  const step = s.active ? Math.min(s.step, 4) : 0;
  const bars = STEP_NAMES.map((_, i) => `<div class="step ${i < step ? "done " + side : ""}"></div>`).join("");
  const lbls = STEP_NAMES.map((n, i) => `<span class="${i < step ? "done" : ""}">${n}</span>`).join("");
  let extra = "";
  if (s.active) {
    extra += `<div class="small">Sweep ${fmtIST(s.sweep + 60)} IST · level <span class="num">${px(s.level, s.digits)}</span></div>`;
    if (s.ep > 0 && s.es >= 1)
      extra += `<div class="plan num"><div><span>Entry</span>${px(s.ep, s.digits)}</div><div><span>SL</span>${px(s.sl, s.digits)}</div><div><span>TP</span>${px(s.tp, s.digits)}</div></div>`;
  }
  const pos = (s.positions || [])[0], ord = (s.orders || [])[0];
  let trade = "";
  if (pos) trade = `<span class="tag info">${pos.side} ${pos.volume}</span> <span class="num ${pos.profit >= 0 ? "up" : "down"}">${money(pos.profit)}</span>`;
  else if (ord) trade = `<span class="tag info">${esc(ord.type)}</span> <span class="small num">@ ${px(ord.price, s.digits)}</span>`;
  if (s.step >= 5 && s.active) trade += ` <span class="small">${esc(s.lines[4])}</span>`;
  const nn = nextNews(s, now);
  const news = nn && nn.t - now < 6 * 3600
    ? `<div class="news ${nn.imp === 2 ? "hi" : "md"}">${nn.imp === 2 ? "🔴" : "🟠"} ${esc(nn.cur)} ${esc(nn.name)} · ${fmtIST(nn.t)} (${until(nn.t, now)})</div>` : "";
  const chg = s.change === undefined ? "" : `<span class="chg num ${s.change >= 0 ? "up" : "down"}">${s.change >= 0 ? "+" : ""}${s.change}%</span>`;
  return `<a class="card ${info.cls}" href="#/s/${encodeURIComponent(s.symbol)}">
    <div class="row"><span class="sym">${esc(s.symbol)}</span>${info.tag}<span class="price num">${px(s.bid, s.digits)}</span>${chg}</div>
    <div><div class="steps">${bars}</div><div class="steplbl">${lbls}</div></div>
    ${extra}
    ${trade ? `<div class="row">${trade}</div>` : ""}
    ${news}
  </a>`;
}

function renderDash() {
  const o = state.overview;
  if (!o) return;
  const now = o.now;
  let list = [...o.symbols];
  const rank = (s) => (s.positions?.length ? 100 : 0) + (s.orders?.length ? 50 : 0) + (s.active ? 10 + s.step : 0);
  list.sort((a, b) => rank(b) - rank(a) || a.symbol.localeCompare(b.symbol));
  if (state.filter === "active") list = list.filter((s) => s.active);
  if (state.filter === "trades") list = list.filter((s) => s.positions?.length || s.orders?.length);
  if (state.filter === "news") list = list.filter((s) => { const n = nextNews(s, now); return n && n.t - now < 3600; });
  const count = (f) => o.symbols.filter(f).length;
  const chips = [
    ["all", `All ${o.symbols.length}`],
    ["active", `Setups ${count((s) => s.active)}`],
    ["trades", `Trades ${count((s) => s.positions?.length || s.orders?.length)}`],
    ["news", `News < 1h ${count((s) => { const n = nextNews(s, now); return n && n.t - now < 3600; })}`],
  ].map(([k, t]) => `<span class="chip ${state.filter === k ? "on" : ""}" data-f="${k}">${t}</span>`).join("");
  $("#view").innerHTML = `
    <div class="bar">${chips}<span class="spacer"></span><span class="clock">${fmtIST(now, true)} IST</span></div>
    ${list.length ? `<div class="grid">${list.map((s) => card(s, now)).join("")}</div>` : `<div class="empty">Nothing here right now.</div>`}`;
  document.querySelectorAll(".chip[data-f]").forEach((c) => c.onclick = () => { state.filter = c.dataset.f; renderDash(); });
}

// ---------- Pair detail ----------
function renderDetailShell(sym) {
  $("#view").innerHTML = `
    <a class="back" href="#/">← All pairs</a>
    <div class="dhead" id="dhead"><span class="sym">${esc(sym)}</span></div>
    <div class="split">
      <div class="panel">
        <div class="tfs">${Object.keys(TF_SEC).map((tf) => `<span class="chip ${tf === "M1" ? "on" : ""}" data-tf="${tf}">${tf}</span>`).join("")}</div>
        <div class="chartbox" id="chart"></div>
      </div>
      <div class="side">
        <div class="panel"><h3>Setup</h3><div id="setup"></div></div>
        <div class="panel"><h3>Trade</h3><div id="trade"></div></div>
        <div class="panel"><h3>News (24h)</h3><div id="dnews"></div></div>
      </div>
    </div>`;
}

function makeChart() {
  const el = $("#chart");
  const chart = LightweightCharts.createChart(el, {
    autoSize: true,
    layout: { background: { color: "#171a21" }, textColor: "#8b93a7" },
    grid: { vertLines: { color: "#1f232c" }, horzLines: { color: "#1f232c" } },
    timeScale: { timeVisible: true, secondsVisible: false, borderColor: "#262b36", rightOffset: 8 },
    rightPriceScale: { borderColor: "#262b36" },
    crosshair: { mode: 0 },
  });
  const series = chart.addCandlestickSeries({
    upColor: "#22c55e", downColor: "#ef4444", borderVisible: false, wickUpColor: "#22c55e", wickDownColor: "#ef4444",
  });
  return { chart, series, lines: [], tf: "M1", lastTime: 0, prev4h: null };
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
  const bull = s.dir === 1, c = bull ? "#22c55e" : "#ef4444";
  if (s.ob) { add(s.ob.top, "#3b82f6", "15M OB", 0, 2); add(s.ob.bot, "#3b82f6", "", 0, 2); }
  if (s.ob1) { add(s.ob1.p1, "#a78bfa", "1M OB", 2); add(s.ob1.p2, "#a78bfa", "", 2); }
  if (s.ep > 0 && s.es >= 1) { add(s.ep, "#e6e8ee", "ENTRY", 0, 2); add(s.sl, "#ef4444", "SL", 0, 2); add(s.tp, "#22c55e", "TP", 0, 2); }
  const step = TF_SEC[ctx.tf];
  const t = Math.floor(s.sweep / step) * step + IST_OFF;
  ctx.series.setMarkers(s.sweep ? [{ time: t, position: bull ? "belowBar" : "aboveBar", color: c,
    shape: bull ? "arrowUp" : "arrowDown", text: "sweep" }] : []);
}

async function loadCandles(sym, full) {
  const ctx = chartCtx;
  if (!ctx) return;
  const data = await api(`/api/candles?symbol=${encodeURIComponent(sym)}&tf=${ctx.tf}&count=${full ? 600 : 3}`);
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
  $("#dhead").innerHTML = `<span class="sym">${esc(sym)}</span>${info.tag}
    <span class="price num" style="margin-left:0">${px(s.bid, s.digits)}</span>
    <span class="small num">spread ${s.spread ?? "–"}</span>
    ${s.change === undefined ? "" : `<span class="chg num ${s.change >= 0 ? "up" : "down"}">${s.change >= 0 ? "+" : ""}${s.change}%</span>`}`;

  if (!s.active) {
    $("#setup").innerHTML = `<div class="small">No live setup. Waiting for a 1M close beyond the previous 4H high / low.</div>`;
  } else {
    const items = STEP_NAMES.map((n, i) => {
      const done = i < Math.min(s.step, 4);
      const txt = s.lines[i] || n;
      return `<li class="${done ? "" : "pending"}"><span class="ic">${done ? "✅" : "⬜"}</span><span>${esc(done ? txt : n + ": waiting")}</span></li>`;
    }).join("");
    const res = s.step >= 5 ? `<li><span class="ic">${/TP/.test(s.lines[4]) ? "🏆" : "❌"}</span><span>${esc(s.lines[4])}</span></li>` : "";
    $("#setup").innerHTML = `<ul class="checklist">${items}${res}</ul>
      <div class="small" style="margin-top:10px">${esc(s.sweep_text[1] || "")}</div>
      <div class="small">${s.posted ? "Posted to Telegram" : "Not posted to Telegram"}</div>`;
  }

  const pos = s.positions || [], ord = s.orders || [];
  let t = "";
  pos.forEach((p) => t += `<div class="kv num"><span>Position</span><span>${p.side} ${p.volume} @ ${px(p.open, s.digits)}</span>
    <span>SL / TP</span><span>${px(p.sl, s.digits)} / ${px(p.tp, s.digits)}</span>
    <span>P/L</span><span class="${p.profit >= 0 ? "up" : "down"}">${money(p.profit)}</span>
    <span>Opened</span><span>${fmtIST(p.time, true)} IST</span></div>`);
  ord.forEach((x) => t += `<div class="kv num" style="margin-top:8px"><span>Order</span><span>${esc(x.type)} ${x.volume} @ ${px(x.price, s.digits)}</span>
    <span>SL / TP</span><span>${px(x.sl, s.digits)} / ${px(x.tp, s.digits)}</span>
    <span>Expires</span><span>${x.expiry ? fmtIST(x.expiry, true) + " IST" : "GTC"}</span></div>`);
  if (!t && s.active && s.ep > 0 && s.es >= 1)
    t = `<div class="kv num"><span>Plan</span><span>${s.dir === 1 ? "BUY" : "SELL"} @ ${px(s.ep, s.digits)}</span>
      <span>SL / TP</span><span>${px(s.sl, s.digits)} / ${px(s.tp, s.digits)}</span></div>`;
  $("#trade").innerHTML = t || `<div class="small">No position or order.</div>`;

  const news = (s.news || []).filter((n) => n.t >= now - 3600).sort((a, b) => a.t - b.t);
  $("#dnews").innerHTML = news.length ? news.map((n) =>
    `<div class="news ${n.imp === 2 ? "hi" : "md"}" style="margin-bottom:6px">${n.imp === 2 ? "🔴" : "🟠"} ${esc(n.cur)} ${esc(n.name)}<br>
     <span class="num">${fmtIST(n.t, true)} IST · ${until(n.t, now)}</span></div>`).join("")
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
    await loadCandles(sym, true);
    overlays(ctx, state.overview?.symbols.find((x) => x.symbol === sym));
  });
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
  $("#view").innerHTML = `<div class="bar">${[7, 30, 90].map((d) => `<span class="chip" data-d="${d}">${d} days</span>`).join("")}</div><div id="tr"></div>`;
  let days = 30;
  const load = async () => {
    document.querySelectorAll(".chip[data-d]").forEach((c) => c.classList.toggle("on", +c.dataset.d === days));
    let d;
    try { d = await api(`/api/trades?days=${days}`); } catch (e) { banner(e.message); return; }
    const st = d.stats;
    const row = (t) => `<tr><td>${fmtIST(t.close_time, true)}</td><td>${esc(t.symbol)}</td>
      <td class="${t.side === "BUY" ? "up" : "down"}">${t.side}</td><td class="r num">${t.volume}</td>
      <td class="r num">${t.open}</td><td class="r num">${t.close}</td><td>${t.reason}</td>
      <td class="r num ${t.profit >= 0 ? "up" : "down"}">${money(t.profit)}</td></tr>`;
    const openRows = d.open.map((p) => `<tr><td>${fmtIST(p.time, true)}</td><td>${esc(p.symbol)}</td>
      <td class="${p.side === "BUY" ? "up" : "down"}">${p.side}</td><td class="r num">${p.volume}</td>
      <td class="r num">${p.open}</td><td class="r num">${p.sl} / ${p.tp}</td>
      <td class="r num ${p.profit >= 0 ? "up" : "down"}">${money(p.profit)}</td></tr>`).join("");
    const ordRows = d.orders.map((o) => `<tr><td>${fmtIST(o.time, true)}</td><td>${esc(o.symbol)}</td><td>${esc(o.type)}</td>
      <td class="r num">${o.volume}</td><td class="r num">${o.price}</td><td class="r num">${o.sl} / ${o.tp}</td>
      <td>${o.expiry ? fmtIST(o.expiry, true) : "GTC"}</td></tr>`).join("");
    $("#tr").innerHTML = `
      <div class="stats">
        <div class="stat"><span>Net P/L</span><b class="num ${st.net >= 0 ? "up" : "down"}">${money(st.net)}</b></div>
        <div class="stat"><span>Win rate</span><b class="num">${st.win_rate}%</b></div>
        <div class="stat"><span>Trades</span><b class="num">${st.trades}</b></div>
        <div class="stat"><span>Wins / Losses</span><b class="num"><span class="up">${st.wins}</span> / <span class="down">${st.losses}</span></b></div>
      </div>
      <div class="panel section"><h3>Open positions</h3>${openRows ? `<div class="tablewrap"><table>
        <tr><th>Opened IST</th><th>Pair</th><th>Side</th><th class="r">Lots</th><th class="r">Entry</th><th class="r">SL / TP</th><th class="r">P/L</th></tr>${openRows}</table></div>` : `<div class="empty">None</div>`}</div>
      <div class="panel section"><h3>Pending orders</h3>${ordRows ? `<div class="tablewrap"><table>
        <tr><th>Placed IST</th><th>Pair</th><th>Type</th><th class="r">Lots</th><th class="r">Price</th><th class="r">SL / TP</th><th>Expires IST</th></tr>${ordRows}</table></div>` : `<div class="empty">None</div>`}</div>
      <div class="panel section"><h3>By pair</h3>${d.per_symbol.length ? `<div class="tablewrap"><table>
        <tr><th>Pair</th><th class="r">Trades</th><th class="r">Win rate</th><th class="r">Net</th></tr>
        ${d.per_symbol.map((p) => `<tr><td>${esc(p.symbol)}</td><td class="r num">${p.trades}</td><td class="r num">${Math.round(p.wins / p.trades * 100)}%</td>
          <td class="r num ${p.net >= 0 ? "up" : "down"}">${money(p.net)}</td></tr>`).join("")}</table></div>` : `<div class="empty">No closed trades.</div>`}</div>
      <div class="panel section"><h3>Closed trades</h3>${d.closed.length ? `<div class="tablewrap"><table>
        <tr><th>Closed IST</th><th>Pair</th><th>Side</th><th class="r">Lots</th><th class="r">Entry</th><th class="r">Exit</th><th>By</th><th class="r">P/L</th></tr>
        ${d.closed.map(row).join("")}</table></div>` : `<div class="empty">No closed trades.</div>`}</div>`;
  };
  document.querySelectorAll(".chip[data-d]").forEach((c) => c.onclick = () => { days = +c.dataset.d; load(); });
  every(10000, load);
  every(5000, loadOverview);
}

// ---------- News ----------
function renderNews() {
  const o = state.overview;
  if (!o) return;
  const now = o.now, map = new Map();
  o.symbols.forEach((s) => (s.news || []).forEach((n) => {
    const k = `${n.t}|${n.cur}|${n.name}`;
    if (!map.has(k)) map.set(k, { ...n, pairs: new Set() });
    map.get(k).pairs.add(s.symbol);
  }));
  const list = [...map.values()].filter((n) => n.t >= now - 3600).sort((a, b) => a.t - b.t);
  $("#view").innerHTML = `<div class="bar"><span class="small">Red / orange news for the watched pairs, next 24 hours (MT5 calendar)</span>
    <span class="spacer"></span><span class="clock">${fmtIST(now, true)} IST</span></div>
    <div class="panel">${list.length ? `<div class="tablewrap"><table>
      <tr><th>Time IST</th><th></th><th>Impact</th><th>Cur</th><th>Event</th><th>Pairs</th></tr>
      ${list.map((n) => `<tr style="${n.t < now ? "opacity:.5" : ""}"><td class="num">${fmtIST(n.t, true)}</td><td class="small">${until(n.t, now)}</td>
        <td>${n.imp === 2 ? `<span class="tag bear">HIGH</span>` : `<span class="tag warn">MED</span>`}</td>
        <td>${esc(n.cur)}</td><td>${esc(n.name)}</td><td class="small">${[...n.pairs].map(esc).join(", ")}</td></tr>`).join("")}
    </table></div>` : `<div class="empty">No red / orange news in the next 24 hours.</div>`}</div>`;
}

// ---------- router ----------
function route() {
  stopTimers();
  if (chartCtx) { chartCtx.chart.remove(); chartCtx = null; }
  const h = location.hash || "#/";
  const nav = h.startsWith("#/trades") ? "trades" : h.startsWith("#/news") ? "news" : "dash";
  document.querySelectorAll("nav a").forEach((a) => a.classList.toggle("on", a.dataset.nav === nav));
  if (h.startsWith("#/s/")) return showDetail(decodeURIComponent(h.slice(4)));
  if (nav === "trades") return showTrades();
  if (nav === "news") { $("#view").innerHTML = `<div class="empty">Loading…</div>`; return every(10000, async () => { await loadOverview(); renderNews(); }); }
  if (!state.overview) $("#view").innerHTML = `<div class="empty">Loading…</div>`;
  every(2000, async () => { await loadOverview(); renderDash(); });
}
window.addEventListener("hashchange", route);
route();
