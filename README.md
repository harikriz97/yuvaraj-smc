# Yuvaraj SMC

4H-sweep SMC strategy for MT5: indicators, a Telegram/auto-trade EA, a TradingView port, and a web dashboard.

## Strategy flow
1. **4H sweep**: a 1-minute candle closes beyond the previous 4H high (bearish) or low (bullish).
2. **15M OB + FVG**: an existing, fresh OB is touched after the sweep.
3. **5M close** beyond the OB.
4. **1M OB entry**: limit order, SL beyond the 15M OB + buffer, TP 1:2.

## Files
| File | What |
|---|---|
| `SMC_Strategy.mq5` | Indicator: strategy logic, drawings, publishes state |
| `SMC_Telegram.mq5` | EA: Telegram posts, news warnings, demo auto-trade, writes `smc_state_<SYMBOL>.json` for the app |
| `H4_Sweep_BG.mq5`, `ICT_OB_FVG.mq5`, `IST_Time.mq5`, `TV_Draw_Tools.mq5` | Chart helpers |
| `YSMC_TradingView.pine` | TradingView version |
| `app/` | SMC Desk web dashboard (read-only) |

## SMC Desk (web app)
Needs MT5 running with the SMC_Telegram EA on each pair's chart.

```
cd app
start.bat            # installs requirements, opens http://localhost:8800
```

- **Pairs**: every watched pair, setup step, entry/SL/TP, open trade, next red/orange news
- **Pair page**: live chart (M1–H4) with prev 4H levels, OB, entry/SL/TP
- **Trades**: P/L, win rate, per-pair stats, open positions, pending orders
- **News**: red/orange events for the watched pairs, next 24h, IST

The app only reads data. It never places orders or sends Telegram messages.
The Telegram bot token lives only in the MT5 EA inputs, never in this repo.

## Always on (laptop)
`app/SMC_autostart.vbs` (a copy is in the Windows Startup folder) runs `app/autostart.ps1` hidden at login:
it checks every minute and starts MT5 and the web server if they are not running (log: `app/autostart.log`).
Stop: `powershell -File app\autostart.ps1 -Stop`. Remove from Startup to disable.
