"""
SMC Desk - read-only web dashboard for the MT5 SMC strategy.

Data sources (nothing here trades or sends Telegram messages):
  * MQL5/Files/smc_state_<SYMBOL>.json  written every 2 s by the SMC_Telegram EA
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

MAGIC = 260726            # SMC_Telegram EA magic number
STALE_SECS = 30           # state file older than this -> EA not running for that symbol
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


# ---------------------------------------------------------------- MT5 thread
def _connect():
    if mt5.terminal_info() is None and not mt5.initialize():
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
    _cache["positions"] = [_position_dict(p) for p in (mt5.positions_get() or []) if p.magic == MAGIC]
    _cache["orders"] = [_order_dict(o) for o in (mt5.orders_get() or []) if o.magic == MAGIC]
    _cache["refreshed"] = time.time()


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
    for k in ("leg", "sweep", "h4"):
        st[k] = _utc(st.get(k))
    if st.get("ob"):
        st["ob"]["t"] = _utc(st["ob"]["t"])
    if st.get("ob1"):
        st["ob1"]["t1"] = _utc(st["ob1"]["t1"])
        st["ob1"]["t2"] = _utc(st["ob1"]["t2"])
    for n in st.get("news", []):
        n["t"] = _utc(n["t"])
    step = st.get("step", 0)
    # same rule as the EA: a setup lives in its own 4H candle, a filled trade (step >= 4) is followed
    st["active"] = bool(st["leg"]) and step >= 1 and (st["leg"] >= st["h4"] or step >= 4)
    return st


# ---------------------------------------------------------------- API
@app.get("/api/overview")
def overview():
    syms = []
    for st in _read_states():
        st = _convert(st)
        st["positions"] = [p for p in _cache["positions"] if p["symbol"] == st["symbol"]]
        st["orders"] = [o for o in _cache["orders"] if o["symbol"] == st["symbol"]]
        syms.append(st)
    age = time.time() - _cache["refreshed"] if _cache["refreshed"] else None
    return {"now": int(time.time()), "account": _cache["account"], "mt5_age": age, "symbols": syms}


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
        if not ins or not outs or ins[0].magic != MAGIC:
            continue
        i, o = ins[0], outs[-1]
        closed.append({
            "position": pid, "symbol": i.symbol, "side": "BUY" if i.type == 0 else "SELL",
            "volume": i.volume, "open_time": _utc(i.time), "open": i.price,
            "close_time": _utc(o.time), "close": o.price,
            "profit": round(sum(d.profit + d.commission + d.swap for d in ds), 2),
            "reason": {4: "SL", 5: "TP"}.get(o.reason, "manual"),
        })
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


@app.get("/api/trades")
def trades(days: int = Query(30, ge=1, le=365)):
    res = _ask(("trades", days), _trades, days)
    return {**res, "open": _cache["positions"], "orders": _cache["orders"]}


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
                tr = trades(30)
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
    if st["active"] and key and key != old.get("sweep"):
        out.append((f"{sym} · {side} 4H sweep", f"Level {f(st.get('level', 0))} · {_hm(key + 60)} IST"))
        old.update(sweep=key, step=1)
    if st["active"] and key == old.get("sweep") and step > old.get("step", 0):
        for n in range(old.get("step", 0) + 1, step + 1):
            if n == 2:
                out.append((f"{sym} · 15M OB touched ✓", f"{side} setup · waiting for the 5M close"))
            elif n == 3:
                out.append((f"{sym} · 5M close ✓", f"{side} setup · 1M entry next"))
            elif n == 4 and st.get("ep"):
                out.append((f"{sym} · {'BUY' if bull else 'SELL'} entry placed",
                            f"Entry {f(st['ep'])} · SL {f(st['sl'])} · TP {f(st['tp'])}"))
            elif n >= 5:
                res = (st.get("lines") or [""] * 5)[4] or "Setup finished"
                out.append((f"{sym} · {'🏆' if 'TP' in res else '❌'} result", res))
        old["step"] = step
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
                                vapid_claims={"sub": "https://harikriz97.github.io/smc-desk/"}, headers={"Urgency": "high"})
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
