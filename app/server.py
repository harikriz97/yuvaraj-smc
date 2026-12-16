"""
SMC Desk - read-only web dashboard for the MT5 SMC strategy.

Data sources (nothing here trades or sends Telegram messages):
  * MQL5/Files/smc_state_<SYMBOL>.json  written every minute by live/engine.py (new concept)
    (setup state, OB, entry plan, prices, spread, news) -> read straight from disk, never blocks
  * the running MT5 terminal via the MetaTrader5 package (account, positions, orders, candles, history)

MT5 can stall for minutes on one symbol, so:
  * every MetaTrader5 call runs on ONE worker thread (the package hangs when used from several threads)
  * account / positions / orders are refreshed in the background and served from a cache
  * candles and history wait at most CALL_TIMEOUT seconds, then the last good answer is returned

All times returned by the API are real UTC epoch seconds; the web page shows them in IST.
Run:  python -m uvicorn server:app --host 127.0.0.1 --port 8800   (or start.bat)
"""
import json
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from concurrent.futures import TimeoutError as FutureTimeout
from datetime import datetime, timedelta, timezone
from pathlib import Path

import MetaTrader5 as mt5
from fastapi import FastAPI, HTTPException, Query
from fastapi.staticfiles import StaticFiles
import importlib.util as _ilu
_ns = _ilu.spec_from_file_location("live_news", Path(__file__).parent.parent / "live" / "news.py")
live_news = _ilu.module_from_spec(_ns)
_ns.loader.exec_module(live_news)                 # engine's ForexFactory reader (shared cache file)

TAG = "NC"                # only trades placed by the new-concept engine (comment 'NC ...'); old EA trades are hidden
MAGIC = 260726            # live/engine.py (new concept) uses the same magic as the old SMC_Telegram EA
STALE_SECS = 150          # state file older than this -> engine not running for that symbol (engine writes every minute)
CALL_TIMEOUT = 15         # seconds a request waits for MT5 before using the cache
REFRESH_SECS = 2          # background refresh of account / positions / orders
WEB_DIR = Path(__file__).parent / "web"

TF = {
    "M1": mt5.TIMEFRAME_M1, "M5": mt5.TIMEFRAME_M5, "M15": mt5.TIMEFRAME_M15,
    "H1": mt5.TIMEFRAME_H1, "H4": mt5.TIMEFRAME_H4, "D1": mt5.TIMEFRAME_D1,
}
ORDER_TYPES = {2: "BUY LIMIT", 3: "SELL LIMIT", 4: "BUY STOP", 5: "SELL STOP"}

app = FastAPI(title="SMC Desk")
_mt5 = ThreadPoolExecutor(max_workers=1, thread_name_prefix="mt5")
_cache = {"account": None, "positions": [], "orders": [], "files": None, "refreshed": 0}
_answers = {}                     # last good candles / trades answer per request key
_srv_off = 7200                   # broker server time - UTC (seconds); refreshed from the state files
_ticks = {}                       # sym -> (bid, ask, at) of the FOREX.com terminal, refreshed every 2 s
_vpu = {}                         # sym -> USD per 1.0 price move per standard lot (paper lots + commission)
COMM_PER_LOT = 5.0                # FundingPips: $5 per lot round trip on FX + gold, indices $0 (deal history 15 Dec)


def _is_fx(sym):
    return len(sym) == 6 and sym.isalpha() and not sym.startswith("XAU")


# ---------------------------------------------------------------- MT5 thread
def _connect():
    if mt5.terminal_info() is None and not mt5.initialize(path="C:/Program Files/MetaTrader 5/terminal64.exe"):   # FOREX.com MT5 (not FundingPips)
        raise RuntimeError(f"MT5 not connected: {mt5.last_error()}")


def _utc(server_t):
    """broker server epoch -> real UTC epoch (0 stays 0)"""
    return int(server_t) - _srv_off if server_t else 0


def _position_dict(p):
    return {"ticket": p.ticket, "symbol": p.symbol, "side": "BUY" if p.type == 0 else "SELL",
            "volume": p.volume, "open": p.price_open, "sl": p.sl, "tp": p.tp, "price": p.price_current,
            "profit": round(p.profit + p.swap, 2), "time": _utc(p.time), "comment": p.comment}


def _order_dict(o):
    return {"ticket": o.ticket, "symbol": o.symbol, "type": ORDER_TYPES.get(o.type, str(o.type)),
            "volume": o.volume_current, "price": o.price_open, "sl": o.sl, "tp": o.tp,
            "time": _utc(o.time_setup), "expiry": _utc(o.time_expiration), "comment": o.comment}


def _refresh():
    _connect()
    if _cache["files"] is None:
        _cache["files"] = Path(mt5.terminal_info().data_path) / "MQL5" / "Files"
    acc = mt5.account_info()
    if acc is not None:
        _cache["account"] = {
            "login": acc.login, "server": acc.server, "currency": acc.currency,
            "balance": acc.balance, "equity": acc.equity, "profit": acc.profit,
            "demo": acc.trade_mode == mt5.ACCOUNT_TRADE_MODE_DEMO,
        }
    _cache["positions"] = [_position_dict(p) for p in (mt5.positions_get() or []) if p.magic == MAGIC and p.comment.startswith(TAG)]
    _cache["orders"] = [_order_dict(o) for o in (mt5.orders_get() or []) if o.magic == MAGIC and o.comment.startswith(TAG)]
    _cache["refreshed"] = time.time()
    for st in _cache["files"].glob("smc_state_*.json"):   # user 15 Dec: live price for the running paper P/L
        tk = mt5.symbol_info_tick(st.stem[len("smc_state_"):])
        if tk is not None and tk.bid:
            _ticks[st.stem[len("smc_state_"):]] = (tk.bid, tk.ask, time.time())
    if time.time() - _vpu.get("_t", 0) > 600:          # paper lot size: USD per 1.0 price move per standard lot
        for st in _cache["files"].glob("smc_state_*.json"):
            sym = st.stem[len("smc_state_"):]
            i = mt5.symbol_info(sym)
            if i is not None and i.trade_tick_size and i.trade_contract_size:
                std = 100 if sym.startswith("XAU") else 100000 if _is_fx(sym) else i.trade_contract_size
                _vpu[sym] = i.trade_tick_value / i.trade_tick_size * std / i.trade_contract_size
        _vpu["_t"] = time.time()


def _refresher():
    busy = None
    while True:
        if busy is None or busy.done():              # never queue a second refresh behind a stalled one
            busy = _mt5.submit(_refresh)
        time.sleep(REFRESH_SECS)


threading.Thread(target=_refresher, daemon=True, name="refresher").start()


def _ask(key, fn, *args):
    """run fn on the MT5 thread; on a stall / error return the last good answer for this key"""
    try:
        res = _mt5.submit(fn, *args).result(timeout=CALL_TIMEOUT)
        _answers[key] = res
        return res
    except FutureTimeout:
        reason = "MT5 is busy (stalled)"
    except Exception as e:                           # noqa: BLE001 - report any MT5 failure to the page
        reason = str(e)
    if key in _answers:
        return {**_answers[key], "cached": True, "note": reason}
    raise HTTPException(503, reason)


# ---------------------------------------------------------------- state files
def _read_states():
    global _srv_off
    if _cache["files"] is None:
        raise HTTPException(503, "Connecting to MT5…")
    states = []
    for f in sorted(_cache["files"].glob("smc_state_*.json")):
        try:
            st = json.loads(f.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue                                 # being rewritten right now - next poll gets it
        st["stale"] = time.time() - st.get("updated", 0) > STALE_SECS
        if not st["stale"]:
            _srv_off = st.get("srv_off", _srv_off)
        states.append(st)
    return states


def _convert(st):
    """server times in a state file -> UTC, plus derived fields"""
    for k in ("leg", "sweep", "h4", "exp"):
        st[k] = _utc(st.get(k))
    if st.get("ob"):
        st["ob"]["t"] = _utc(st["ob"]["t"])
    if st.get("ob1"):
        st["ob1"]["t1"] = _utc(st["ob1"]["t1"])
        st["ob1"]["t2"] = _utc(st["ob1"]["t2"])
    for n in st.get("news", []):
        n["t"] = _utc(n["t"])
    step = st.get("step", 0)
    # same rule as the EA: a setup waits for its OB touch until exp (sweep + 12 h); a taken trade (step >= 4) is followed
    st["active"] = bool(st["leg"]) and step >= 1 and ((st.get("exp") or 0) >= time.time() or step >= 4)
    return st


def _day_news(sym):
    """user 15 Dec: card colour for the whole IST day - 2 = red news on the pair today (Telegram / paper skip), 1 = orange, 0 = none"""
    try:
        now = datetime.now(IST)
        t0 = int(now.replace(hour=0, minute=0, second=0, microsecond=0).timestamp())
        curs = live_news.CUR.get(sym) or [sym[:3], sym[3:6]]
        return max([n["imp"] for n in live_news._load() if n["cur"] in curs and t0 <= n["t"] < t0 + 86400] or [0])
    except Exception:                                 # news must never break the dashboard
        return 0


# ---------------------------------------------------------------- API
@app.get("/api/overview")
def overview():
    syms = []
    try:                                              # user 15 Dec: a card shows an entry / TP / SL only for a Telegram-rule trade
        cfg = json.loads(ENGINE_CFG.read_text(encoding="utf-8"))
        ent = {(g["sym"], str(g["entry_t"])): g for g in json.loads(ENGINE_STATE.read_text(encoding="utf-8"))["sigs"].values()
               if g.get("mode") == "cisd" and g.get("entry_t")}
    except (OSError, ValueError, KeyError):
        cfg, ent = {}, {}
    paper_open = _paper(3650, want_open=True)
    for st in _read_states():
        g = ent.get((st.get("symbol"), st.get("ekey"))) if st.get("ekey") else None
        if g is not None and not _tg_rule(g, cfg):
            st.update(step=0, leg=0, es=0, ep=0.0, sl=0.0, tp=0.0, ekey="", rkey="",
                      lines=["Off-rule trade hidden (news day / outside hours)", "", "", "", ""])
        st = _convert(st)
        st["positions"] = [p for p in _cache["positions"] if p["symbol"] == st["symbol"]] + \
            [{k: v for k, v in t.items() if k != "_x"} for t in paper_open if t["symbol"] == st["symbol"]]
        st["orders"] = [o for o in _cache["orders"] if o["symbol"] == st["symbol"]]
        st["day_news"] = _day_news(st["symbol"])
        syms.append(st)
    age = time.time() - _cache["refreshed"] if _cache["refreshed"] else None
    return {"now": int(time.time()), "account": _paper_account(), "mt5_age": age, "symbols": syms}


def _paper_account():
    """user 15 Dec: header / equity = the paper account (50k from paper_start_ist + every paper trade's P/L since)"""
    acc = dict(_cache["account"] or {})
    try:
        bal0 = json.loads(ENGINE_CFG.read_text(encoding="utf-8")).get("paper_balance")
    except (OSError, ValueError):
        bal0 = None
    if not bal0:
        return _cache["account"]
    bal = round(bal0 + sum(t["profit"] for t in _paper(3650)), 2)
    acc.update(balance=bal, equity=round(bal + sum(t["profit"] for t in _paper(3650, want_open=True)), 2), profit=0.0)
    return acc


def _candles(symbol, tf, count):
    _connect()
    rates = mt5.copy_rates_from_pos(symbol, TF[tf], 0, count)
    if rates is None:
        raise RuntimeError(f"no data for {symbol}: {mt5.last_error()}")
    h4 = mt5.copy_rates_from_pos(symbol, mt5.TIMEFRAME_H4, 0, 2)
    bars = [{"time": _utc(r["time"]), "open": float(r["open"]), "high": float(r["high"]),
             "low": float(r["low"]), "close": float(r["close"])} for r in rates]
    prev = None
    if h4 is not None and len(h4) == 2:
        prev = {"high": float(h4[0]["high"]), "low": float(h4[0]["low"]), "t": _utc(h4[0]["time"])}
    return {"symbol": symbol, "tf": tf, "bars": bars, "prev4h": prev}


@app.get("/api/candles")
def candles(symbol: str, tf: str = "M1", count: int = Query(300, ge=1, le=5000)):
    if tf not in TF:
        raise HTTPException(400, "tf must be one of " + ", ".join(TF))
    return _ask(("candles", symbol, tf, count), _candles, symbol, tf, count)


def _trades(days):
    _connect()
    now = datetime.now(timezone.utc)
    deals = mt5.history_deals_get(now - timedelta(days=days + 1), now + timedelta(days=2)) or []
    by_pos = {}
    for d in deals:
        by_pos.setdefault(d.position_id, []).append(d)
    closed = []
    for pid, ds in by_pos.items():
        ins = [d for d in ds if d.entry == 0]
        outs = [d for d in ds if d.entry in (1, 3)]
        if not ins or not outs or ins[0].magic != MAGIC or not ins[0].comment.startswith(TAG):
            continue
        i, o = ins[0], outs[-1]
        if _utc(i.time) < _fresh_from():
            continue                                  # before the MSS restart (user: old trades removed)
        closed.append({
            "position": pid, "symbol": i.symbol, "side": "BUY" if i.type == 0 else "SELL",
            "volume": i.volume, "open_time": _utc(i.time), "open": i.price,
            "close_time": _utc(o.time), "close": o.price,
            "profit": round(sum(d.profit + d.commission + d.swap for d in ds), 2),
            "reason": {4: "SL", 5: "TP"}.get(o.reason, "manual"),
        })
    closed += [{k: v for k, v in t.items() if k != "_x"} for t in _paper(days)]
    if days == 1:                                     # user 15 Dec: app shows TODAY's trades only (IST day)
        today = datetime.now(IST).date()
        closed = [t for t in closed if datetime.fromtimestamp(t["close_time"], IST).date() == today]
    closed.sort(key=lambda t: t["close_time"], reverse=True)
    wins = sum(1 for t in closed if t["profit"] > 0)
    per = {}
    for t in closed:
        s = per.setdefault(t["symbol"], {"symbol": t["symbol"], "trades": 0, "wins": 0, "net": 0.0})
        s["trades"] += 1
        s["wins"] += t["profit"] > 0
        s["net"] = round(s["net"] + t["profit"], 2)
    return {
        "days": days,
        "stats": {"trades": len(closed), "wins": wins, "losses": len(closed) - wins,
                  "win_rate": round(wins / len(closed) * 100, 1) if closed else 0,
                  "net": round(sum(t["profit"] for t in closed), 2)},
        "per_symbol": sorted(per.values(), key=lambda s: s["net"], reverse=True),
        "closed": closed,
    }


ENGINE_STATE = Path(__file__).parent.parent / "live" / "state" / "engine_state.json"
ENGINE_CFG = Path(__file__).parent.parent / "live" / "config.json"


def _fresh_from():
    try:
        return json.loads(ENGINE_CFG.read_text(encoding="utf-8")).get("fresh_from", 0)
    except (OSError, ValueError):
        return 0


PAPER_SKIP = Path(__file__).parent / "paper_skip.json"   # {"paper-SYM-tq": "why"}


def _paper(days, want_open=False):
    """new-concept signals that were NOT placed in MT5 (before the engine went live / skipped) -> paper trades.
    P/L = R x (risk_pct of balance), so they read like the real trades. volume shows 'paper'."""
    try:
        sigs = json.loads(ENGINE_STATE.read_text(encoding="utf-8"))["sigs"].values()
        cfg = json.loads(ENGINE_CFG.read_text(encoding="utf-8"))
        risk = cfg.get("risk_pct", 0.25)
    except (OSError, ValueError, KeyError):
        return []
    bal = cfg.get("paper_balance") or (_cache["account"] or {}).get("balance", 0)   # user 15 Dec: paper account 50k
    r_money = bal * risk / 100
    p0 = cfg.get("paper_start_ist")
    start = datetime.strptime(p0, "%Y-%m-%d").replace(tzinfo=IST).date() if p0 else None
    today = datetime.now(IST).date()
    out = []
    try:                                              # user 16 Dec: trades removed from the paper account (e.g. low-stop rule: never filled)
        skip = set(json.loads(PAPER_SKIP.read_text(encoding="utf-8")))
    except (OSError, ValueError):
        skip = set()
    for g in sigs:
        if g.get("ticket"):
            continue                                  # real MT5 trade - comes from the deal history
        if f"paper-{g.get('sym')}-{g.get('tq')}" in skip:
            continue
        if g.get("mode") == "ob50" and not g.get("fill_t"):
            continue                                  # 50% limit not filled yet -> no paper trade
        if g.get("mode") == "cisd" and not g.get("entry_t"):
            continue                                  # CISD concept: no entry yet
        if not _tg_rule(g, cfg):
            continue                                  # user 15 Dec: paper = same rules as Telegram (entry 09-18 IST, no red news day)
        t_open = _utc(g["tq"] + 60)
        if t_open < _fresh_from() or g.get("note"):
            continue                                  # only fresh signals the engine saw live (no start-up back-fill)
        if datetime.fromtimestamp(t_open, IST).date() < (start or today):   # paper account start day (today only if none)
            continue
        if time.time() - t_open > days * 86400:
            continue
        side = "SELL" if g["side"] == "bear" else "BUY"
        vpu, dist = _vpu.get(g["sym"]), abs(g["entry"] - g["sl"])
        lots = r_money / (dist * vpu) if vpu and dist else 0.0
        comm = round(lots * COMM_PER_LOT, 2) if _is_fx(g["sym"]) or g["sym"].startswith("XAU") else 0.0
        vol = f"{lots:.2f} paper" if lots else "paper"
        if g.get("res") and not want_open:
            out.append({"position": f"paper-{g['sym']}-{g['tq']}", "symbol": g["sym"], "side": side, "volume": vol,
                        "open_time": t_open, "open": g["entry"], "close_time": _utc(g["res_t"] + 60),
                        "close": g.get("exit", g["tp"] if g["res"] == "TP" else g["sl"]), "commission": -comm, "digits": g.get("digits", 5), "R": round(g.get("R", 2 if g["res"] == "TP" else -1), 2),
                        "profit": round(r_money * g.get("R", 2 if g["res"] == "TP" else -1) - comm, 2), "reason": g["res"],
                        "_x": dict(sym=g["sym"], bear=g["side"] == "bear", e=g["entry"], sl=g["sl"], tp=g["tp"], lots=lots, vpu=vpu or 0,
                                   comm=comm, risk=r_money, srv_in=g["tq"] + 60, srv_out=g["res_t"])})
        elif not g.get("res") and want_open:
            bear = g["side"] == "bear"
            tk = _ticks.get(g["sym"])
            px_now = (tk[1] if bear else tk[0]) if tk else g["entry"]   # a buy closes at the bid, a sell at the ask
            fl = (g["entry"] - px_now if bear else px_now - g["entry"]) * (vpu or 0) * lots
            span = (g["tp"] - g["sl"]) or 1
            out.append({"ticket": f"paper-{g['sym']}-{g['tq']}", "symbol": g["sym"], "side": side, "volume": vol,
                        "open": g["entry"], "sl": g["sl"], "tp": g["tp"], "price": px_now, "profit": round(fl - comm, 2),
                        "R_now": round(fl / r_money, 2) if r_money else 0, "digits": g.get("digits", 5), "commission": -comm,
                        "pos": round(min(1, max(0, (px_now - g["sl"]) / span)), 3), "epos": round((g["entry"] - g["sl"]) / span, 3),
                        "time": t_open, "comment": f"{'CISD' if g.get('mode') == 'cisd' else 'NC50' if g.get('mode') == 'ob50' else 'NC'} paper {g['tf']} OB",
                        "_x": dict(sym=g["sym"], bear=g["side"] == "bear", e=g["entry"], sl=g["sl"], tp=g["tp"], lots=lots, vpu=vpu or 0,
                                   comm=comm, risk=r_money, srv_in=g["tq"] + 60, srv_out=None)})
    return out


def _ist_hour(srv_t):
    return datetime.fromtimestamp(_utc(srv_t), IST).hour


def _tg_rule(g, cfg):
    """the Telegram rule (user 11 Dec): alert sent, entry inside tg_hours_ist, no red news day on the pair"""
    a, b = (int(x) for x in str(cfg.get("tg_hours_ist", "0-24")).split("-"))
    return bool(g.get("tg_mid")) and not g.get("quiet") and a <= _ist_hour(g["entry_t"]) < b


def _perf():
    """user 15 Dec: paper account performance since paper_start_ist - equity curve, max drawdown, win/loss stats, daily P/L"""
    try:
        cfg = json.loads(ENGINE_CFG.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        cfg = {}
    bal0 = cfg.get("paper_balance") or 0
    p0 = cfg.get("paper_start_ist")
    t0 = int(datetime.strptime(p0, "%Y-%m-%d").replace(tzinfo=IST).timestamp()) if p0 else int(time.time())
    hist = sorted(_paper(3650), key=lambda t: t["close_time"])
    bal, peak, mdd, mdd_pct, streak, worst_streak = bal0, bal0, 0.0, 0.0, 0, 0
    curve, days = [[t0, bal0]], {}
    for t in hist:
        bal = round(bal + t["profit"], 2)
        curve.append([t["close_time"], bal])
        peak = max(peak, bal)
        if peak - bal > mdd:
            mdd, mdd_pct = round(peak - bal, 2), round((peak - bal) / peak * 100, 2) if peak else 0.0
        streak = streak + 1 if t["profit"] < 0 else 0
        worst_streak = max(worst_streak, streak)
        d = datetime.fromtimestamp(t["close_time"], IST).strftime("%Y-%m-%d")
        x = days.setdefault(d, {"day": d, "net": 0.0, "trades": 0, "wins": 0})
        x["net"] = round(x["net"] + t["profit"], 2); x["trades"] += 1; x["wins"] += t["profit"] > 0
    wins = [t["profit"] for t in hist if t["profit"] > 0]
    loss = [t["profit"] for t in hist if t["profit"] <= 0]
    today = datetime.now(IST).strftime("%Y-%m-%d")
    return {"start": bal0, "start_t": t0, "balance": bal, "net": round(bal - bal0, 2), "net_pct": round((bal - bal0) / bal0 * 100, 2) if bal0 else 0,
            "today": days.get(today, {"net": 0.0, "trades": 0, "wins": 0}), "curve": curve, "peak": peak,
            "max_dd": mdd, "max_dd_pct": mdd_pct, "trades": len(hist), "wins": len(wins), "losses": len(loss),
            "win_rate": round(len(wins) / len(hist) * 100, 1) if hist else 0,
            "pf": round(sum(wins) / -sum(loss), 2) if loss and sum(loss) else None,
            "avg_win": round(sum(wins) / len(wins), 2) if wins else 0, "avg_loss": round(sum(loss) / len(loss), 2) if loss else 0,
            "best": max([t["profit"] for t in hist], default=0), "worst": min([t["profit"] for t in hist], default=0),
            "max_loss_streak": worst_streak, "commission": round(sum(t.get("commission", 0) for t in hist), 2),
            "R": round(sum(t.get("R", 0) for t in hist), 2), "days": sorted(days.values(), key=lambda x: x["day"])}


@app.get("/api/trades")
def trades(days: int = Query(30, ge=1, le=365)):
    res = _ask(("trades", days), _trades, days)
    try:
        dd = _ask(("intraday",), _intraday)
    except HTTPException:
        dd = None
    return {**res, "open": _cache["positions"] + [{k: v for k, v in t.items() if k != "_x"} for t in _paper(days, want_open=True)],
            "orders": _cache["orders"], "perf": _perf(), "dd": dd}


_dd_cache = {"t": 0, "v": None}


def _intraday():
    """user 15 Dec: FundingPips-style drawdown of the paper account WITH open-trade price swings.
    Every paper trade from its entry to its exit, minute by minute on FOREX.com M1 bars: floating P/L at the bar's worst price
    (low for a buy, high for a sell; capped at SL / TP) + realised balance -> equity low. Daily loss is measured from the
    server-midnight balance (FP resets at broker midnight); max loss from the start balance. Runs on the MT5 thread."""
    if time.time() - _dd_cache["t"] < 60 and _dd_cache["v"]:
        return _dd_cache["v"]
    cfg = json.loads(ENGINE_CFG.read_text(encoding="utf-8"))
    bal0 = cfg.get("paper_balance") or 0
    lim_d, lim_m = cfg.get("fp_daily_loss_pct", 5.0), cfg.get("fp_max_loss_pct", 10.0)
    trades = [t["_x"] for t in _paper(3650) + _paper(3650, want_open=True) if t.get("_x")]
    now_srv = int(time.time()) + _srv_off
    profit_at = {}
    for t in _paper(3650):
        x = t.get("_x")
        if x:
            profit_at[x["srv_out"]] = profit_at.get(x["srv_out"], 0.0) + t["profit"]
    flo_w, flo_c = {}, {}
    for x in trades:
        end = x["srv_out"] or now_srv
        r = mt5.copy_rates_range(x["sym"], mt5.TIMEFRAME_M1, datetime.fromtimestamp(x["srv_in"], timezone.utc),
                                 datetime.fromtimestamp(end + 60, timezone.utc))
        if r is None or not x["vpu"] or not x["lots"]:
            continue
        k = x["vpu"] * x["lots"]; sg = -1 if x["bear"] else 1
        lo_cap, hi_cap = -abs(x["e"] - x["sl"]) * k, abs(x["tp"] - x["e"]) * k
        for b in r:
            t = int(b["time"])
            if t < x["srv_in"] or t > end:
                continue
            worst = b["high"] if x["bear"] else b["low"]
            fw = max(lo_cap, min(hi_cap, sg * (worst - x["e"]) * k)) - x["comm"]
            fc = max(lo_cap, min(hi_cap, sg * (b["close"] - x["e"]) * k)) - x["comm"]
            flo_w[t] = flo_w.get(t, 0.0) + fw
            flo_c[t] = flo_c.get(t, 0.0) + fc
    closes = sorted(profit_at)
    def bal_at(t):                                    # realised balance just before minute t's bar (closes at or after t not yet in)
        return bal0 + sum(profit_at[c] for c in closes if c < t)
    pts = sorted(set(flo_w) | {c + 60 for c in closes})       # the minute after a close shows the new balance
    peak, mdd, mdd_t, series = bal0, 0.0, None, []
    days = {}
    for t in pts:
        b = bal_at(t)
        el, ec = b + flo_w.get(t, 0.0), b + flo_c.get(t, 0.0)
        if peak - el > mdd:
            mdd, mdd_t = peak - el, t
        peak = max(peak, ec, b)
        day = datetime.fromtimestamp(t, timezone.utc).strftime("%Y-%m-%d")   # server date (FP daily reset)
        d = days.setdefault(day, {"day": day, "start": b, "low": el, "low_t": t})
        if el < d["low"]:
            d.update(low=el, low_t=t)
        series.append([t - _srv_off, round(ec, 2), round(el, 2)])
    today = datetime.fromtimestamp(now_srv, timezone.utc).strftime("%Y-%m-%d")
    td = days.get(today, {"start": bal_at(now_srv), "low": bal_at(now_srv), "low_t": None})
    day_loss = max(0.0, td["start"] - td["low"])
    worst_day = max(days.values(), key=lambda d: d["start"] - d["low"], default=None)
    v = {"daily_limit_pct": lim_d, "max_limit_pct": lim_m, "start": bal0,
         "today_loss": round(day_loss, 2), "today_loss_pct": round(day_loss / td["start"] * 100, 2) if td["start"] else 0,
         "today_low": round(td["low"], 2), "today_low_t": td["low_t"] - _srv_off if td["low_t"] else None,
         "max_dd": round(mdd, 2), "max_dd_pct": round(mdd / bal0 * 100, 2) if bal0 else 0, "max_dd_t": mdd_t - _srv_off if mdd_t else None,
         "lowest_equity": round(min([p[2] for p in series], default=bal0), 2),
         "worst_day": {"day": worst_day["day"], "loss": round(max(0.0, worst_day["start"] - worst_day["low"]), 2)} if worst_day else None,
         "series": series[-1500:]}
    _dd_cache.update(t=time.time(), v=v)
    return v


# ---------------------------------------------------------------- phone relay
# phone/phone_config.json (never committed): {"url": "<Apps Script /exec>", "secret": "...", "view": "..."}
# Every PHONE_SECS the dashboard data is pushed there; the installed phone app reads it with the view key.
PHONE_CFG = Path(__file__).parent / "phone" / "phone_config.json"
PHONE_SECS = 10
CANDLE_SECS = 60
PHONE_BARS = {"M1": 120, "M5": 150}
_phone = {"last_ok": 0, "error": ""}


def _relay(cfg, body):
    import urllib.request
    req = urllib.request.Request(cfg["url"], data=json.dumps(body, separators=(",", ":")).encode(),
                                 headers={"Content-Type": "text/plain"})
    with urllib.request.urlopen(req, timeout=40) as r:
        return json.loads(r.read().decode())


def _compact(bars):
    return [[b["time"], b["open"], b["high"], b["low"], b["close"]] for b in bars]


def _phone_sender():
    candles_at = 0
    while True:
        time.sleep(PHONE_SECS - time.time() % PHONE_SECS)
        try:
            cfg = json.loads(PHONE_CFG.read_text(encoding="utf-8"))
            if not str(cfg.get("url", "")).startswith("https://script.google.com/") or len(cfg.get("secret", "")) < 24:
                continue
            ov = overview()
            try:
                tr = trades(1)
            except HTTPException:
                tr = None
            # small dashboard snapshot every PHONE_SECS (the phone's "laptop online" signal)
            snap = {"ts": int(time.time()), "overview": ov, "trades": tr,
                    "vapid": VAPID_PUB.read_text().strip() if VAPID_PUB.exists() else ""}
            res = _relay(cfg, {"secret": cfg["secret"], "snap": snap})
            if res.get("ok"):
                _phone.update(last_ok=time.time(), error="")
            else:
                _phone["error"] = str(res.get("error"))[:80]
            # chart candles (most of the bytes) only every CANDLE_SECS, in their own blob
            if time.time() - candles_at >= CANDLE_SECS:
                candles = {}
                for st in ov["symbols"]:
                    sym, c = st["symbol"], {}
                    for tf, n in PHONE_BARS.items():
                        try:
                            r = _ask(("candles", sym, tf, n), _candles, sym, tf, n)
                            c[tf] = _compact(r["bars"])
                            c["prev4h"] = r["prev4h"]
                        except HTTPException:
                            pass
                    if c:
                        candles[sym] = c
                if _relay(cfg, {"secret": cfg["secret"], "candles": {"ts": int(time.time()), "c": candles}}).get("ok"):
                    candles_at = time.time()
        except FileNotFoundError:
            pass                                     # phone relay not set up on this machine
        except Exception as e:                       # noqa: BLE001 - never log the url / secret, only the error type
            _phone["error"] = type(e).__name__


threading.Thread(target=_phone_sender, daemon=True, name="phone").start()


# ---------------------------------------------------------------- phone push notifications
# The phone app subscribes (Web Push) and stores the subscription in the relay with its view key.
# This loop watches the EA state files and pushes: new 4H sweep, each step, entry, fill, result,
# and red/orange news within 30 min for a live setup / open trade.  Keys: phone/vapid_private.pem (never committed).
VAPID_KEY = Path(__file__).parent / "phone" / "vapid_private.pem"
VAPID_PUB = Path(__file__).parent / "phone" / "vapid_public.txt"
PUSH_STATE = Path(__file__).parent / "phone" / "push_state.json"
PUSH_SECS = 5
NEWS_MINS = 30
IST = timezone(timedelta(hours=5, minutes=30))
_push = {"sent": 0, "error": "", "subs": 0}


def _hm(t):
    return datetime.fromtimestamp(t, IST).strftime("%H:%M")


def _events(st, old, now):
    """compare one symbol's state with what was last notified -> list of (title, body)"""
    sym, d = st["symbol"], st.get("digits", 5)
    f = lambda v: f"{v:.{d}f}"
    bull = st.get("dir") == 1
    side = "🟢 Bullish" if bull else "🔴 Bearish"
    out = []
    key, step = st.get("sweep") or 0, st.get("step", 0) if st["active"] else 0
    # new concept (live/engine.py): push only what needs attention - touch, entry, result (sweeps / OB lists stay in the app)
    # each OB touch / entry / result is pushed ONCE (keys from live/engine.py), however the shown setup flips
    seen = old.setdefault("seen", [])
    lines = st.get("lines") or [""] * 5
    if st["active"] and step >= 3 and st.get("tkey") and "t" + st["tkey"] not in seen:
        seen.append("t" + st["tkey"])                # user 7 Dec: NO push on touch - only the small-TF close-out (below)
    if st["active"] and step >= 4 and st.get("ekey") and "e" + st["ekey"] not in seen:
        seen.append("e" + st["ekey"])
        if step == 4 and st.get("ep"):
            out.append((f"{sym} · {'BUY' if bull else 'SELL'} entry",
                        f"Entry {f(st['ep'])} · SL {f(st['sl'])} · TP {f(st['tp'])}\n{lines[1]}"))
    if st["active"] and step >= 5 and st.get("rkey") and "r" + st["rkey"] not in seen:
        seen.append("r" + st["rkey"])
        res = lines[4] or "Setup finished"
        out.append((f"{sym} · {'🏆' if 'TP' in res else '❌'} result", res))
    old["seen"] = seen[-60:]
    old.update(sweep=key, step=step)
    co = st.get("closeout")                       # LTF candle closed back out of the touched OB
    if co and co.get("key") != old.get("co"):
        out.append((co["title"], co["body"]))
        old["co"] = co["key"]
    tickets = sorted(p["ticket"] for p in st.get("positions", []))
    for p in st.get("positions", []):
        if p["ticket"] not in old.get("pos", []):
            out.append((f"{sym} · trade filled", f"{p['side']} {p['volume']} @ {f(p['open'])} · SL {f(p['sl'])} · TP {f(p['tp'])}"))
    old["pos"] = tickets
    seen = set(old.get("news", []))
    if st["active"] or tickets:
        soon = {}
        for n in st.get("news", []):
            if n.get("imp", 0) >= 1 and 0 <= n["t"] - now <= NEWS_MINS * 60 and f"{n['t']}|{n['name']}" not in seen:
                soon.setdefault(n["t"], []).append(n)
                seen.add(f"{n['t']}|{n['name']}")
        for t, ns in sorted(soon.items()):
            lines = [f"{'🔴' if n['imp'] == 2 else '🟠'} {n['cur']} {n['name']}" for n in ns[:4]]
            out.append((f"⚠️ {sym} · news in {max(1, round((t - now) / 60))} min ({_hm(t)} IST)",
                        "\n".join(lines) + "\nCareful with this setup / trade"))
    old["news"] = [k for k in seen if int(k.split("|")[0]) > now - 86400]
    return out


def _push_sender():
    try:
        from pywebpush import webpush, WebPushException
    except ImportError:
        _push["error"] = "pywebpush not installed"
        return
    subs, subs_at = [], 0
    first = not PUSH_STATE.exists()
    try:
        mem = json.loads(PUSH_STATE.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        mem = {}
    mem.setdefault("syms", {}); mem.setdefault("eps", [])
    while True:
        time.sleep(PUSH_SECS)
        try:
            if not VAPID_KEY.exists():
                continue
            cfg = json.loads(PHONE_CFG.read_text(encoding="utf-8"))
            if time.time() - subs_at > 60:
                res = _relay(cfg, {"secret": cfg["secret"], "subs": True})
                if res.get("ok"):
                    subs, subs_at = res["subs"], time.time()
                    _push["subs"] = len(subs)
            msgs = []
            now = int(time.time())
            for st in overview()["symbols"]:
                if st.get("stale"):
                    continue
                old = mem["syms"].setdefault(st["symbol"], {})
                new_sym = not old
                ev = _events(st, old, now)
                if not first and not new_sym:              # first look at a symbol only records its state
                    msgs += [(t, b, st["symbol"]) for t, b in ev]
            first = False
            drop = []
            for sub in subs:
                todo = list(msgs)
                if sub["endpoint"] not in mem["eps"]:
                    todo.insert(0, ("FIFTO SMC alerts ON ✅", "You will get sweeps, entries, results and news here.", ""))
                for title, body, sym in todo:
                    try:
                        webpush(sub, json.dumps({"title": title, "body": body, "sym": sym, "tag": f"{sym}-{title}"}),
                                vapid_private_key=str(VAPID_KEY), ttl=1800,
                                vapid_claims={"sub": "mailto:alerts@fifto-smc.invalid"}, headers={"Urgency": "high"})
                        _push["sent"] += 1
                    except WebPushException as e:
                        code = getattr(e.response, "status_code", 0)
                        if code in (404, 410):
                            drop.append(sub["endpoint"])
                            break
                        _push["error"] = f"push {code}"
                if sub["endpoint"] not in mem["eps"] and sub["endpoint"] not in drop:
                    mem["eps"].append(sub["endpoint"])
            if drop:
                _relay(cfg, {"secret": cfg["secret"], "drop": drop})
                subs = [s for s in subs if s["endpoint"] not in drop]
                mem["eps"] = [e for e in mem["eps"] if e not in drop]
            PUSH_STATE.write_text(json.dumps(mem), encoding="utf-8")
        except FileNotFoundError:
            pass
        except Exception as e:                           # noqa: BLE001 - never log keys / endpoints
            _push["error"] = type(e).__name__


threading.Thread(target=_push_sender, daemon=True, name="push").start()


@app.get("/api/health")
def health():
    age = time.time() - _cache["refreshed"] if _cache["refreshed"] else None
    return {"mt5_connected": _cache["refreshed"] > 0, "last_refresh_secs_ago": age,
            "phone_last_push_secs_ago": time.time() - _phone["last_ok"] if _phone["last_ok"] else None,
            "phone_error": _phone["error"], "push": _push}


app.mount("/", StaticFiles(directory=WEB_DIR, html=True), name="web")
