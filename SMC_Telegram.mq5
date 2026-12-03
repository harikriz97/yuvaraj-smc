//+------------------------------------------------------------------+
//|                                               SMC_Telegram.mq5   |
//|  Telegram for the SMC_Strategy indicator on the same chart.       |
//|  ONE setup = ONE main post + one alert per step:                  |
//|    step 1  4H sweep (bullish / bearish)   -> main post + alert 1  |
//|    step 2  15M OB+FVG range touched       -> edit post + alert 2  |
//|    step 3  5M close beyond the OB         -> edit post + alert 3  |
//|  Alerts are sent as replies to the main post. The main post is    |
//|  edited so its ticks + chart always show the latest progress.     |
//|  Setup = sweep direction + the 4H candle it happened in, so chop  |
//|  re-sweeps in the same 4H candle do NOT create new posts.         |
//|  AUTO TRADE (DEMO ACCOUNTS ONLY): when the 1M OB entry is ready   |
//|  it places a BUY/SELL LIMIT (or market if price is already there) |
//|  with the indicator's SL / TP (1:2). One trade per setup. An      |
//|  unfilled order is cancelled when the setup dies / 4H candle ends.|
//|  On a REAL account it never trades (alerts only).                 |
//|  Needs WebRequest allowed for https://api.telegram.org            |
//+------------------------------------------------------------------+
#property copyright "Yuvaraj SMC"
#property version   "3.00"
#property description "SMC setup -> Telegram post + alerts, and auto trade on DEMO accounts only."

#include <Trade\Trade.mqh>
CTrade   g_trade;

input group "Trading (demo only)"
input bool   InpTrade        = true;   // Auto trade (only on DEMO accounts)
input double InpLots         = 0.10;   // Lot size
input long   InpMagic        = 260726; // Magic number

input group "Telegram"
input string InpBotToken     = "";     // Telegram Bot Token
input string InpChatId       = "";     // Telegram Chat ID (group: -100...)
input int    InpMaxStep      = 5;      // Last step to report (4 = entry with SL/TP, 5 = also trade result)
input bool   InpPostExisting = true;   // On EA start, also post a setup in progress that was never posted
input int    InpShotW        = 1280;   // Screenshot width
input int    InpShotH        = 720;    // Screenshot height

input int    InpNewsMins     = 30;     // Warn on red/orange news this many minutes before (0 = off)
input bool   InpUseWinInet   = true;  // Send via Windows WinINet (MT5 build 6361 WebRequest HTTPS bug)

// MT5 build 6361 (auto-update 30 Nov 2026) broke WebRequest HTTPS: every call returns 1009.
// Windows' own WinINet works, so Telegram calls go through it (needs "Allow DLL imports").
#import "wininet.dll"
long InternetOpenW(string agent, uint accessType, long proxy, long bypass, uint flags);
long InternetConnectW(long hInet, string server, int port, long user, long pass, uint service, uint flags, long ctx);
long HttpOpenRequestW(long hConn, string verb, string obj, string ver, long referrer, long acceptTypes, uint flags, long ctx);
int  HttpSendRequestW(long hReq, string headers, int headersLen, uchar &data[], int dataLen);
int  HttpQueryInfoW(long hReq, uint level, int &buf, int &len, int &index);
int  InternetReadFile(long hFile, uchar &buf[], int toRead, int &read);
int  InternetSetOptionW(long h, uint option, int &value, int len);
int  InternetCloseHandle(long h);
#import

// returns HTTP status code, or -1 on a network failure
int WinInetPost(string path, string headers, uchar &body[], uchar &res[])
{
   ArrayResize(res, 0);
   long hi = InternetOpenW("SMC_Telegram", 0, 0, 0, 0);          // INTERNET_OPEN_TYPE_PRECONFIG
   if(hi == 0) return -1;
   int to = 20000;
   InternetSetOptionW(hi, 2, to, 4);  InternetSetOptionW(hi, 5, to, 4);  InternetSetOptionW(hi, 6, to, 4);
   long hc = InternetConnectW(hi, "api.telegram.org", 443, 0, 0, 3, 0, 0);   // INTERNET_SERVICE_HTTP
   if(hc == 0) { InternetCloseHandle(hi); return -1; }
   // INTERNET_FLAG_SECURE | RELOAD | NO_CACHE_WRITE | NO_COOKIES | NO_UI
   uint fl = 0x00800000 | 0x80000000 | 0x04000000 | 0x00080000 | 0x00000200;
   long hr = HttpOpenRequestW(hc, "POST", path, "HTTP/1.1", 0, 0, fl, 0);
   int code = -1;
   if(hr != 0)
   {
      if(HttpSendRequestW(hr, headers, StringLen(headers), body, ArraySize(body)) != 0)
      {
         int st = 0, len = 4, idx = 0;
         if(HttpQueryInfoW(hr, 19 | 0x20000000, st, len, idx) != 0) code = st;   // STATUS_CODE | FLAG_NUMBER
         uchar buf[]; ArrayResize(buf, 8192);
         int rd = 0;
         while(InternetReadFile(hr, buf, 8192, rd) != 0 && rd > 0)
         {
            int o = ArraySize(res); ArrayResize(res, o + rd); ArrayCopy(res, buf, o, 0, rd);
         }
      }
      InternetCloseHandle(hr);
   }
   InternetCloseHandle(hc); InternetCloseHandle(hi);
   return code;
}

string   g_b;                 // global-variable prefix for this symbol
bool     g_firstRun  = true;
datetime g_waitUntil = 0;     // Telegram rate limit back-off
datetime g_startLocal = 0, g_startServer = 0;   // when this EA (re)started
bool     g_resetPost  = false;                   // post the active setup once after a manual reset

// Manual reset: MQL5\Files\smc_reset.txt holds a unix time. If it is new for this symbol and
// less than 10 min old, forget all stored post ids (e.g. posts deleted in Telegram) and post
// the currently active setup once. Each symbol applies a given reset only once.
void CheckReset()
{
   if(!FileIsExist("smc_reset.txt")) return;
   int h = FileOpen("smc_reset.txt", FILE_READ | FILE_TXT | FILE_ANSI | FILE_SHARE_READ);
   if(h == INVALID_HANDLE) return;
   long rt = StringToInteger(FileReadString(h));
   FileClose(h);
   if(rt <= 0 || (GlobalVariableCheck(GV("resetdone")) && (long)GlobalVariableGet(GV("resetdone")) >= rt)) return;
   GlobalVariableSet(GV("resetdone"), (double)rt);
   if((long)TimeLocal() - rt > 600) return;                  // too old: just mark as done
   GlobalVariablesDeleteAll(g_b + "p_");                      // stored post ids are gone
   g_resetPost = true;
   Print("SMC_Telegram: reset - posting the active setup once");
}

string GV(string name) { return g_b + name; }

//+------------------------------------------------------------------+
// AUTO TRADE (demo only). Plan from SMC_Strategy: es 1 = live pending entry at ep with sl/tp.
double NormLots(double v)
{
   double mn = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN), mx = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double st = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(st > 0) v = MathFloor(v / st + 1e-9) * st;
   return MathMax(mn, MathMin(mx, v));
}

// Cancel ANY pending order of this EA on this symbol whose setup 4H candle is over.
// The setup time is in the order comment: "SMC BUY yyyy.mm.dd hh:mi".
void CancelStaleOrders()
{
   datetime curH4 = iTime(_Symbol, PERIOD_H4, 0);
   if(curH4 == 0) return;
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong t = OrderGetTicket(i);
      if(t == 0 || OrderGetString(ORDER_SYMBOL) != _Symbol || OrderGetInteger(ORDER_MAGIC) != InpMagic) continue;
      string cm = OrderGetString(ORDER_COMMENT);
      int p = StringFind(cm, "20");
      datetime lg = (p >= 0) ? StringToTime(StringSubstr(cm, p, 16)) : 0;
      if(lg > 0 && lg < curH4)
         if(g_trade.OrderDelete(t)) Print("SMC_Trade: cancelled stale order #", t, " (", cm, ") - its 4H candle is over");
   }
}

void ManageTrade(string c, datetime leg, int dir)
{
   static datetime retryAt = 0;
   static bool warned = false;
   if(!InpTrade) return;
   if(AccountInfoInteger(ACCOUNT_TRADE_MODE) != ACCOUNT_TRADE_MODE_DEMO) return;    // SAFETY: never on real money
   g_trade.SetExpertMagicNumber(InpMagic);
   CancelStaleOrders();
   if(leg == 0) return;
   if(!GlobalVariableCheck(c + "es")) return;

   int    es = (int)GlobalVariableGet(c + "es");
   int    dg = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double ep = NormalizeDouble(GlobalVariableGet(c + "ep"), dg);
   double sl = NormalizeDouble(GlobalVariableGet(c + "sl"), dg);
   double tp = NormalizeDouble(GlobalVariableGet(c + "tp"), dg);
   bool   bull = (dir == 1);
   string tk = GV("t_" + IntegerToString((long)leg) + "_" + IntegerToString(dir));    // ticket for this setup
   ulong  ticket = GlobalVariableCheck(tk) ? (ulong)GlobalVariableGet(tk) : 0;
   datetime curH4 = iTime(_Symbol, PERIOD_H4, 0);

   g_trade.SetExpertMagicNumber(InpMagic);
   g_trade.SetTypeFillingBySymbol(_Symbol);

   // an order of this setup is still waiting
   if(ticket > 0 && OrderSelect(ticket))
   {
      if(es == 0 || leg < curH4)                                           // setup died / 4H candle over
      {
         if(g_trade.OrderDelete(ticket)) Print("SMC_Trade: cancelled pending order #", ticket, " (setup ended)");
      }
      else if(es == 1 && MathAbs(OrderGetDouble(ORDER_PRICE_OPEN) - ep) > _Point / 2)   // entry OB changed
         g_trade.OrderModify(ticket, ep, sl, tp, ORDER_TIME_GTC, 0);
      return;
   }
   if(ticket > 0) return;                    // already traded this setup (filled or cancelled) -> one trade only
   if(es != 1 || leg < curH4) return;        // only a live entry plan inside its own 4H candle
   if(TimeLocal() < retryAt) return;
   if(!TerminalInfoInteger(TERMINAL_TRADE_ALLOWED) || !MQLInfoInteger(MQL_TRADE_ALLOWED))
   {
      if(!warned) { Print("SMC_Trade: trading not allowed - turn on Algo Trading / 'Allow Algo Trading' for this EA"); warned = true; }
      return;
   }

   double vol = NormLots(InpLots);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK), bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   string cmt = "SMC " + (bull ? "BUY " : "SELL ") + TimeToString(leg, TIME_DATE | TIME_MINUTES);
   // broker-side expiry at the end of the setup's 4H candle (works even if MT5 is closed)
   datetime expiry = leg + PeriodSeconds(PERIOD_H4);
   bool canExpire = (SymbolInfoInteger(_Symbol, SYMBOL_EXPIRATION_MODE) & SYMBOL_EXPIRATION_SPECIFIED) != 0
                    && expiry > TimeCurrent() + 120;
   ENUM_ORDER_TYPE_TIME tt = canExpire ? ORDER_TIME_SPECIFIED : ORDER_TIME_GTC;
   datetime exp = canExpire ? expiry : 0;
   bool ok;
   if(bull)
   {
      if(ask <= sl) return;                                   // price already below SL: skip
      ok = (ask <= ep) ? g_trade.Buy(vol, _Symbol, 0, sl, tp, cmt)
                       : g_trade.BuyLimit(vol, ep, _Symbol, sl, tp, tt, exp, cmt);
   }
   else
   {
      if(bid >= sl) return;                                   // price already above SL: skip
      ok = (bid >= ep) ? g_trade.Sell(vol, _Symbol, 0, sl, tp, cmt)
                       : g_trade.SellLimit(vol, ep, _Symbol, sl, tp, tt, exp, cmt);
   }
   if(ok && g_trade.ResultRetcode() <= TRADE_RETCODE_DONE_PARTIAL)
   {
      ulong t = g_trade.ResultOrder();
      GlobalVariableSet(tk, (double)t);
      Print("SMC_Trade: ", bull ? "BUY" : "SELL", " ", DoubleToString(vol, 2), " @ ", DoubleToString(ep, dg),
            " SL ", DoubleToString(sl, dg), " TP ", DoubleToString(tp, dg), " order #", t);
   }
   else
   {
      Print("SMC_Trade: order failed ", g_trade.ResultRetcode(), " ", g_trade.ResultRetcodeDescription());
      retryAt = TimeLocal() + 60;                             // don't hammer the server
   }
}

//+------------------------------------------------------------------+
int OnInit()
{
   g_b = "SMCS_" + _Symbol + "_";
   if(InpBotToken == "" || InpChatId == "") { Print("SMC_Telegram: Bot token / chat id missing"); return INIT_PARAMETERS_INCORRECT; }
   g_startLocal  = TimeLocal();
   g_startServer = TimeCurrent();
   bool demo = AccountInfoInteger(ACCOUNT_TRADE_MODE) == ACCOUNT_TRADE_MODE_DEMO;
   Print("SMC_Trade: auto trade ", (InpTrade && demo) ? "ON" : "OFF", demo ? " (demo account)" : " (NOT demo - alerts only)",
         ", lots ", DoubleToString(InpLots, 2), ", algo allowed=", (string)(bool)MQLInfoInteger(MQL_TRADE_ALLOWED));
   EventSetTimer(2);
   return INIT_SUCCEEDED;
}
void OnDeinit(const int reason)
{
   EventKillTimer();
   GlobalVariableDel(AliveName());
}

// Only ONE chart per symbol may talk to Telegram. Every EA keeps an "alive"
// heartbeat (name contains its exact chart id); the live chart with the
// smallest id is the owner. (Chart ids are too big to store in a double.)
string AliveName() { return g_b + "alive_" + IntegerToString(ChartID()); }

bool IsOwner()
{
   GlobalVariableSet(AliveName(), (double)TimeLocal());
   string pre = g_b + "alive_";
   long me = ChartID(), best = me;
   for(int i = GlobalVariablesTotal() - 1; i >= 0; i--)
   {
      string n = GlobalVariableName(i);
      if(StringFind(n, pre) != 0) continue;
      if(GlobalVariableGet(n) < (double)(TimeLocal() - 15)) { GlobalVariableDel(n); continue; }   // closed chart
      long id = StringToInteger(StringSubstr(n, StringLen(pre)));
      if(id < best) best = id;
   }
   return best == me;
}
void OnTick() {}

// One Telegram action per timer tick (keeps 11 charts under Telegram's rate limits)
void OnTimer()
{
   static int ticks = 0;
   if(++ticks < 3) { IsOwner(); CheckReset(); return; }     // let every chart register first
   if(!IsOwner()) return;                                    // another chart handles this symbol
   WriteState();                                             // live state for the web app

   // progress published by SMC_Strategy on THIS chart
   string c = g_b + IntegerToString(ChartID()) + "_";
   if(!GlobalVariableCheck(c + "step") || !GlobalVariableCheck(c + "leg")) return;   // indicator not ready
   int      step = (int)GlobalVariableGet(c + "step");
   datetime leg  = (datetime)GlobalVariableGet(c + "leg");
   int      dir  = (int)GlobalVariableGet(c + "dir");
   datetime swT  = (datetime)GlobalVariableGet(c + "key");     // 1M candle of the sweep
   // indicator must have recalculated since this EA started (ignore values left from an old session)
   if(!GlobalVariableCheck(c + "upd") || (datetime)GlobalVariableGet(c + "upd") < g_startLocal) return;
   ManageTrade(c, leg, dir);                                   // orders are not delayed by Telegram limits
   if(TimeLocal() < g_waitUntil) return;
   {
      datetime h4now = iTime(_Symbol, PERIOD_H4, 0);
      bool active = leg != 0 && step >= 1 && (h4now == 0 || leg >= h4now || step >= 4);
      if(CleanupExpired(leg, dir, active)) return;             // one Telegram action per tick
   }
   GlobalVariableSet(GV("dir"), dir);                         // used for captions
   if(leg == 0 || step < 1) return;
   if(step > InpMaxStep) step = InpMaxStep;
   // a setup lives inside its own 4H candle; after that only a filled trade (step >= 4) is followed
   datetime curH4 = iTime(_Symbol, PERIOD_H4, 0);
   if(curH4 > 0 && leg < curH4 && step < 4) return;
   if(curH4 > 0 && leg < curH4 - PeriodSeconds(PERIOD_H4)) return;
   double setup = (double)leg * 2.0 + dir;          // same 4H candle + same direction = same setup

   // every (4H candle + direction) setup keeps its OWN post, so flipping bull/bear/bull
   // inside one 4H candle never creates a second post for the same setup
   string sk = "p_" + IntegerToString((long)leg) + "_" + IntegerToString(dir) + "_";
   string gId = GV(sk + "id"), gStep = GV(sk + "step"), gAl = GV(sk + "al");

   // a setup never posted before is only posted if its sweep happened AFTER this EA started
   // (restart / chart symbol change never re-posts old sweeps), unless InpPostExisting
   // or a fresh manual reset (MQL5\Files\smc_reset.txt) asked to post the active setups once
   if(!GlobalVariableCheck(gId) && !InpPostExisting && !g_resetPost && swT < g_startServer - 60) return;

   if(!GlobalVariableCheck(gId))                                // new setup -> main post
   {
      long id = SendChart(step, 0);
      if(id > 0)
      {
         GlobalVariableSet(gId, (double)id);
         GlobalVariableSet(gStep, step);
         GlobalVariableSet(gAl, 0);
      }
      return;
   }

   long postId   = (long)GlobalVariableGet(gId);
   int  postStep = (int)GlobalVariableGet(gStep);
   int  alerts   = (int)GlobalVariableGet(gAl);
   int  reached  = MathMax(step, postStep);                     // never go backwards

   if(alerts < reached)                                         // next alert (reply to the post)
   {
      if(SendAlert(alerts + 1, postId, GV(sk))) GlobalVariableSet(gAl, alerts + 1);
      return;
   }
   if(step > postStep)                                          // update ticks + chart on the post
   {
      if(SendChart(step, postId) > 0) GlobalVariableSet(gStep, step);
      return;
   }
   if(InpNewsMins > 0) CheckNews(postId, GV(sk));               // red / orange news warning
}

//+------------------------------------------------------------------+
// WEB APP: MQL5\Files\smc_state_<symbol>.json, rewritten every timer tick (read-only for the app)
string JNum(double v, int dg) { return DoubleToString(v, dg); }
string JStr(string s) { return "\"" + JsonEsc(s) + "\""; }

string ObjBox(string name, int dg)                          // {"t1":..,"p1":..,"t2":..,"p2":..} or null
{
   if(ObjectFind(0, name) < 0) return "null";
   return "{\"t1\":" + IntegerToString(ObjectGetInteger(0, name, OBJPROP_TIME, 0)) +
          ",\"p1\":" + JNum(ObjectGetDouble(0, name, OBJPROP_PRICE, 0), dg) +
          ",\"t2\":" + IntegerToString(ObjectGetInteger(0, name, OBJPROP_TIME, 1)) +
          ",\"p2\":" + JNum(ObjectGetDouble(0, name, OBJPROP_PRICE, 1), dg) + "}";
}

string NewsJson()                                           // red/orange news of this symbol, next 24 h
{
   static string cache = "[]";
   static datetime at = 0;
   if(TimeLocal() - at < 60) return cache;
   at = TimeLocal();
   string cur[]; NewsCurrencies(cur);
   datetime now = TimeTradeServer();
   string out = "";
   for(int c = 0; c < ArraySize(cur); c++)
   {
      MqlCalendarValue v[];
      if(CalendarValueHistory(v, now - 3600, now + 86400, NULL, cur[c]) <= 0) continue;
      for(int i = 0; i < ArraySize(v); i++)
      {
         MqlCalendarEvent ev;
         if(!CalendarEventById(v[i].event_id, ev)) continue;
         if(ev.importance != CALENDAR_IMPORTANCE_HIGH && ev.importance != CALENDAR_IMPORTANCE_MODERATE) continue;
         if(out != "") out += ",";
         out += "{\"t\":" + IntegerToString((long)v[i].time) + ",\"imp\":" + (ev.importance == CALENDAR_IMPORTANCE_HIGH ? "2" : "1") +
                ",\"cur\":" + JStr(cur[c]) + ",\"name\":" + JStr(ev.name) + "}";
      }
   }
   cache = "[" + out + "]";
   return cache;
}

void WriteState()
{
   int dg = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   string c = g_b + IntegerToString(ChartID()) + "_";
   double step = GlobalVariableCheck(c + "step") ? GlobalVariableGet(c + "step") : 0;
   long   leg  = GlobalVariableCheck(c + "leg")  ? (long)GlobalVariableGet(c + "leg") : 0;
   int    dir  = GlobalVariableCheck(c + "dir")  ? (int)GlobalVariableGet(c + "dir") : 0;
   long   key  = GlobalVariableCheck(c + "key")  ? (long)GlobalVariableGet(c + "key") : 0;
   int    es   = GlobalVariableCheck(c + "es")   ? (int)GlobalVariableGet(c + "es") : 0;
   long off = (long)(TimeTradeServer() - TimeGMT());
   off = (long)MathRound(off / 1800.0) * 1800;
   string sk = "p_" + IntegerToString(leg) + "_" + IntegerToString(dir) + "_";
   double lvl = ObjectFind(0, "H4SBG_lvl") >= 0 ? ObjectGetDouble(0, "H4SBG_lvl", OBJPROP_PRICE, 0) : 0;

   string j = "{";
   j += "\"symbol\":" + JStr(_Symbol) + ",\"digits\":" + IntegerToString(dg);
   j += ",\"updated\":" + IntegerToString((long)TimeGMT()) + ",\"srv_off\":" + IntegerToString(off);
   j += ",\"step\":" + IntegerToString((int)step) + ",\"dir\":" + IntegerToString(dir);
   j += ",\"leg\":" + IntegerToString(leg) + ",\"sweep\":" + IntegerToString(key);
   j += ",\"h4\":" + IntegerToString((long)iTime(_Symbol, PERIOD_H4, 0));
   j += ",\"es\":" + IntegerToString(es);
   {
      MqlTick tk; double pt = SymbolInfoDouble(_Symbol, SYMBOL_POINT), d1o = iOpen(_Symbol, PERIOD_D1, 0);
      if(SymbolInfoTick(_Symbol, tk))
      {
         j += ",\"bid\":" + JNum(tk.bid, dg) + ",\"ask\":" + JNum(tk.ask, dg);
         if(pt > 0) j += ",\"spread\":" + IntegerToString((int)MathRound((tk.ask - tk.bid) / pt));
         if(d1o > 0) j += ",\"change\":" + DoubleToString((tk.bid - d1o) / d1o * 100, 2);
      }
   }
   j += ",\"ep\":" + JNum(GlobalVariableCheck(c + "ep") ? GlobalVariableGet(c + "ep") : 0, dg);
   j += ",\"sl\":" + JNum(GlobalVariableCheck(c + "sl") ? GlobalVariableGet(c + "sl") : 0, dg);
   j += ",\"tp\":" + JNum(GlobalVariableCheck(c + "tp") ? GlobalVariableGet(c + "tp") : 0, dg);
   j += ",\"level\":" + JNum(lvl, dg);
   j += ",\"posted\":" + (GlobalVariableCheck(GV(sk + "id")) ? "true" : "false");
   j += ",\"lines\":[" + JStr(Clean(Obj("SMCS_p0"))) + "," + JStr(Clean(Obj("SMCS_p1"))) + "," + JStr(Clean(Obj("SMCS_p2"))) +
        "," + JStr(Clean(Obj("SMCS_p3"))) + "," + JStr(Clean(Obj("SMCS_p4"))) + "]";
   j += ",\"sweep_text\":[" + JStr(Obj("H4SBG_lbl1")) + "," + JStr(Obj("H4SBG_lbl2")) + "]";
   j += ",\"ob\":" + (ObjectFind(0, "SMCS_obT") >= 0 && ObjectFind(0, "SMCS_obB") >= 0
          ? "{\"t\":" + IntegerToString(ObjectGetInteger(0, "SMCS_obT", OBJPROP_TIME, 0)) +
            ",\"top\":" + JNum(ObjectGetDouble(0, "SMCS_obT", OBJPROP_PRICE, 0), dg) +
            ",\"bot\":" + JNum(ObjectGetDouble(0, "SMCS_obB", OBJPROP_PRICE, 0), dg) +
            ",\"label\":" + JStr(Obj("SMCS_obX")) + "}"
          : "null");
   j += ",\"ob1\":" + ObjBox("SMCS_ob1", dg);
   j += ",\"news\":" + NewsJson();
   j += "}";

   uchar u[]; int n = StringToCharArray(j, u, 0, WHOLE_ARRAY, CP_UTF8) - 1;
   string tmp = "smc_state_" + _Symbol + ".tmp", fin = "smc_state_" + _Symbol + ".json";
   int h = FileOpen(tmp, FILE_WRITE | FILE_BIN);
   if(h == INVALID_HANDLE) return;
   FileWriteArray(h, u, 0, n);
   FileClose(h);
   FileMove(tmp, 0, fin, FILE_REWRITE);                     // atomic swap: the app never reads half a file
}

//+------------------------------------------------------------------+
// NEWS: high (red) / medium (orange) impact events of this symbol's currencies within
// InpNewsMins minutes -> one reply on the live setup post (each event only once per post).
void NewsCurrencies(string &cur[])
{
   ArrayResize(cur, 0);
   string s[3];
   s[0] = SymbolInfoString(_Symbol, SYMBOL_CURRENCY_BASE);
   s[1] = SymbolInfoString(_Symbol, SYMBOL_CURRENCY_PROFIT);
   s[2] = "";
   string u = _Symbol; StringToUpper(u);
   if(StringFind(u, "DE40") >= 0 || StringFind(u, "GER") >= 0 || StringFind(u, "DAX") >= 0) s[2] = "EUR";
   if(StringFind(u, "US30") >= 0 || StringFind(u, "USTEC") >= 0 || StringFind(u, "NAS") >= 0 ||
      StringFind(u, "US500") >= 0 || StringFind(u, "XAU") >= 0) s[2] = "USD";
   for(int i = 0; i < 3; i++)
   {
      if(StringLen(s[i]) != 3 || s[i] == "XAU" || s[i] == "XAG") continue;
      bool dup = false;
      for(int j = 0; j < ArraySize(cur); j++) if(cur[j] == s[i]) dup = true;
      if(!dup) { int n = ArraySize(cur); ArrayResize(cur, n + 1); cur[n] = s[i]; }
   }
}

string NewsIST(datetime serverT)
{
   long off = (long)(TimeTradeServer() - TimeGMT());
   off = (long)MathRound(off / 1800.0) * 1800;
   MqlDateTime s; TimeToStruct((datetime)(serverT - off + 19800), s);
   return StringFormat("%02d:%02d IST", s.hour, s.min);
}

void CheckNews(long postId, string base)
{
   static datetime nextCheck = 0;
   if(TimeLocal() < nextCheck) return;
   nextCheck = TimeLocal() + 30;                                 // calendar check every 30 s is enough
   string cur[]; NewsCurrencies(cur);
   datetime now = TimeTradeServer();
   string txt = "", marks[];
   datetime first = 0;
   for(int c = 0; c < ArraySize(cur); c++)
   {
      MqlCalendarValue v[];
      if(CalendarValueHistory(v, now, now + InpNewsMins * 60 + 59, NULL, cur[c]) <= 0) continue;
      for(int i = 0; i < ArraySize(v); i++)
      {
         if(v[i].time < now) continue;
         string mk = base + "nv" + IntegerToString((long)v[i].id);
         if(GlobalVariableCheck(mk)) continue;                   // already warned on this post
         MqlCalendarEvent ev;
         if(!CalendarEventById(v[i].event_id, ev)) continue;
         if(ev.importance != CALENDAR_IMPORTANCE_HIGH && ev.importance != CALENDAR_IMPORTANCE_MODERATE) continue;
         txt += "\n" + (ev.importance == CALENDAR_IMPORTANCE_HIGH ? "🔴 " : "🟠 ") + cur[c] + " " + ev.name +
                "  (" + NewsIST(v[i].time) + ")";
         if(first == 0 || v[i].time < first) first = v[i].time;
         int n = ArraySize(marks); ArrayResize(marks, n + 1); marks[n] = mk;
      }
   }
   if(txt == "") return;
   int mins = (int)MathMax(0, (first - now + 59) / 60);
   string msg = "⚠️ " + _Symbol + " - NEWS in " + IntegerToString(mins) + " min" + txt +
                "\nCareful with this setup / open trade.";
   uchar body[];
   AddStr(body, "chat_id=" + UrlEncode(InpChatId) + "&text=" + UrlEncode(msg) +
                "&reply_to_message_id=" + IntegerToString(postId) + "&allow_sending_without_reply=true");
   string res;
   if(!Post("sendMessage", "Content-Type: application/x-www-form-urlencoded\r\n", body, res)) { nextCheck = 0; return; }
   for(int i = 0; i < ArraySize(marks); i++) GlobalVariableSet(marks[i], 1);
   long id = JsonInt(res, "message_id");                          // keep id so cleanup deletes it with the post
   for(int r = 6; r <= 9 && id > 0; r++)
      if(!GlobalVariableCheck(base + "r" + IntegerToString(r))) { GlobalVariableSet(base + "r" + IntegerToString(r), (double)id); break; }
}

//+------------------------------------------------------------------+
string Obj(string name) { return ObjectFind(0, name) >= 0 ? ObjectGetString(0, name, OBJPROP_TEXT) : ""; }

string Clean(string s)
{
   StringReplace(s, " [OK]", "");
   int p = StringFind(s, ") ");
   if(p >= 0 && p < 3) s = StringSubstr(s, p + 2);   // drop "1) "
   return s;
}

bool IsBull() { return (int)GlobalVariableGet(GV("dir")) == 1; }

string Caption(int step)
{
   string l1 = Obj("SMCS_p0"), l2 = Obj("SMCS_p1"), l3 = Obj("SMCS_p2"), l4 = Obj("SMCS_p3");
   string swept = Obj("H4SBG_lbl2");
   string c = (IsBull() ? "🟢 " : "🔴 ") + _Symbol + "  |  " + (IsBull() ? "BULLISH" : "BEARISH") + " setup\n";
   c += "\n✅ " + Clean(l1);
   if(swept != "") c += "\n      " + swept;
   c += "\n" + (step >= 2 ? "✅ " + Clean(l2) : "⬜ 15M OB+FVG touch: waiting");
   c += "\n" + (step >= 3 ? "✅ " + Clean(l3) : "⬜ 5M close beyond OB: waiting");
   if(InpMaxStep >= 4) c += "\n" + (step >= 4 ? "✅ " + Clean(l4) : "⬜ 1M OB entry: waiting");
   if(InpMaxStep >= 5 && step >= 4)
   {
      string l5 = Clean(Obj("SMCS_p4"));
      c += "\n" + (step >= 5 ? (StringFind(l5, "TP") >= 0 ? "🏆 " : "❌ ") + l5 : "⏳ Trade running");
   }
   return c;
}

string AlertText(int n)
{
   string dirTxt = IsBull() ? "BULLISH" : "BEARISH";
   if(n == 1) return (IsBull() ? "🟢 " : "🔴 ") + _Symbol + " - 4H sweep " + dirTxt + "\n" + Clean(Obj("SMCS_p0")) + "\n" + Obj("H4SBG_lbl2");
   if(n == 2) return "🟦 " + _Symbol + " - OB touched (" + dirTxt + ")\n" + Clean(Obj("SMCS_p1"));
   if(n == 3) return "✅ " + _Symbol + " - 5M close " + (IsBull() ? "above" : "below") + " OB\n" + Clean(Obj("SMCS_p2"));
   if(n == 4) return "🎯 " + _Symbol + " - " + Clean(Obj("SMCS_p3"));
   string l5 = Clean(Obj("SMCS_p4"));
   return (StringFind(l5, "TP") >= 0 ? "🏆 " : "❌ ") + _Symbol + " - " + l5;
}

// postId = 0 -> new post; otherwise edit that post. Returns message id (>0) on success.
long SendChart(int step, long postId)
{
   ChartRedraw();
   string file = "smc_tg_" + _Symbol + ".png";
   if(!ChartScreenShot(0, file, InpShotW, InpShotH, ALIGN_RIGHT))
   { Print("SMC_Telegram: screenshot failed ", GetLastError()); return 0; }
   Sleep(300);
   return SendPhoto(file, Caption(step), postId);
}

// sends alert n as a reply to the post; remembers its message id so it can be deleted later
bool SendAlert(int n, long replyTo, string base)
{
   uchar body[];
   AddStr(body, "chat_id=" + UrlEncode(InpChatId) + "&text=" + UrlEncode(AlertText(n)) +
                "&reply_to_message_id=" + IntegerToString(replyTo) + "&allow_sending_without_reply=true");
   string res;
   if(!Post("sendMessage", "Content-Type: application/x-www-form-urlencoded\r\n", body, res)) return false;
   long id = JsonInt(res, "message_id");
   if(id > 0) GlobalVariableSet(base + "r" + IntegerToString(n), (double)id);
   return true;
}

bool DeleteMsg(long id)
{
   if(id <= 0) return true;
   uchar body[]; AddStr(body, "chat_id=" + UrlEncode(InpChatId) + "&message_id=" + IntegerToString(id));
   string res;
   if(Post("deleteMessage", "Content-Type: application/x-www-form-urlencoded\r\n", body, res)) return true;
   // already gone / too old to delete -> nothing more we can do
   return StringFind(res, "not found") >= 0 || StringFind(res, "can't be deleted") >= 0;
}

// Expired setup = its post exists, no trade was filled (step < 4) and it is no longer the live setup
// (its 4H candle ended or a newer sweep replaced it). Delete the post and all its reply alerts.
// One setup per call (Telegram rate limits). Returns true if it did something.
bool CleanupExpired(datetime curLeg, int curDir, bool curActive)
{
   string pre = g_b + "p_";
   for(int i = GlobalVariablesTotal() - 1; i >= 0; i--)
   {
      string n = GlobalVariableName(i);
      if(StringFind(n, pre) != 0 || StringSubstr(n, StringLen(n) - 3) != "_id") continue;
      string mid = StringSubstr(n, StringLen(pre), StringLen(n) - StringLen(pre) - 3);   // "<leg>_<dir>"
      int us = StringFind(mid, "_");
      if(us < 0) continue;
      long lg = StringToInteger(StringSubstr(mid, 0, us));
      int  dr = (int)StringToInteger(StringSubstr(mid, us + 1));
      if(curActive && lg == (long)curLeg && dr == curDir) continue;         // still the live setup
      string base = pre + mid + "_";
      if(GlobalVariableCheck(base + "step") && (int)GlobalVariableGet(base + "step") >= 4) continue;   // trade taken: keep
      // delete replies then the post; on a network error keep the ids and retry later (max 5 tries)
      bool allOk = true;
      for(int r = 1; r <= 9 && allOk; r++)
      {
         string rn = base + "r" + IntegerToString(r);
         if(!GlobalVariableCheck(rn)) continue;
         if(DeleteMsg((long)GlobalVariableGet(rn))) GlobalVariableDel(rn); else allOk = false;
      }
      if(allOk && !DeleteMsg((long)GlobalVariableGet(n))) allOk = false;
      if(!allOk)
      {
         double tries = GlobalVariableCheck(base + "del") ? GlobalVariableGet(base + "del") + 1 : 1;
         GlobalVariableSet(base + "del", tries);
         g_waitUntil = TimeLocal() + 20;                          // try again a bit later
         if(tries < 5) return true;
      }
      GlobalVariablesDeleteAll(base);
      Print("SMC_Telegram: expired setup removed from Telegram (", mid, ")", allOk ? "" : " - gave up after 5 tries");
      return true;
   }
   return false;
}

//+------------------------------------------------------------------+
string JsonEsc(string s)
{
   StringReplace(s, "\\", "\\\\"); StringReplace(s, "\"", "\\\""); StringReplace(s, "\n", "\\n");
   return s;
}

long JsonInt(string json, string field)
{
   int p = StringFind(json, "\"" + field + "\":");
   if(p < 0) return 0;
   return StringToInteger(StringSubstr(json, p + StringLen(field) + 3, 20));
}

void AddStr(uchar &buf[], string s)
{
   uchar tmp[]; int n = StringToCharArray(s, tmp, 0, WHOLE_ARRAY, CP_UTF8) - 1;
   if(n <= 0) return;
   int o = ArraySize(buf); ArrayResize(buf, o + n);
   ArrayCopy(buf, tmp, o, 0, n);
}

long SendPhoto(string file, string caption, long postId)
{
   int h = FileOpen(file, FILE_READ | FILE_BIN);
   if(h == INVALID_HANDLE) { Print("SMC_Telegram: cannot open ", file); return 0; }
   uchar img[]; FileReadArray(h, img); FileClose(h);

   string b = "----smcboundary" + IntegerToString(GetTickCount());
   uchar body[];
   AddStr(body, "--" + b + "\r\nContent-Disposition: form-data; name=\"chat_id\"\r\n\r\n" + InpChatId + "\r\n");
   string method;
   if(postId == 0)
   {
      method = "sendPhoto";
      AddStr(body, "--" + b + "\r\nContent-Disposition: form-data; name=\"caption\"\r\n\r\n" + caption + "\r\n");
      AddStr(body, "--" + b + "\r\nContent-Disposition: form-data; name=\"photo\"; filename=\"chart.png\"\r\nContent-Type: image/png\r\n\r\n");
   }
   else
   {
      method = "editMessageMedia";
      AddStr(body, "--" + b + "\r\nContent-Disposition: form-data; name=\"message_id\"\r\n\r\n" + IntegerToString(postId) + "\r\n");
      AddStr(body, "--" + b + "\r\nContent-Disposition: form-data; name=\"media\"\r\n\r\n"
                   "{\"type\":\"photo\",\"media\":\"attach://chart\",\"caption\":\"" + JsonEsc(caption) + "\"}\r\n");
      AddStr(body, "--" + b + "\r\nContent-Disposition: form-data; name=\"chart\"; filename=\"chart.png\"\r\nContent-Type: image/png\r\n\r\n");
   }
   int o = ArraySize(body); ArrayResize(body, o + ArraySize(img)); ArrayCopy(body, img, o);
   AddStr(body, "\r\n--" + b + "--\r\n");

   string res;
   if(!Post(method, "Content-Type: multipart/form-data; boundary=" + b + "\r\n", body, res)) return 0;
   long id = JsonInt(res, "message_id");
   return id > 0 ? id : postId;
}

string UrlEncode(string s)
{
   uchar u[]; int n = StringToCharArray(s, u, 0, WHOLE_ARRAY, CP_UTF8) - 1;
   string out = "";
   for(int i = 0; i < n; i++)
   {
      uchar c = u[i];
      if((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.' || c == '~')
         out += CharToString(c);
      else out += StringFormat("%%%02X", c);
   }
   return out;
}

bool Post(string method, string headers, uchar &body[], string &response)
{
   int code;
   bool dllOk = MQLInfoInteger(MQL_DLLS_ALLOWED) != 0;
   if(InpUseWinInet && dllOk)
   {
      uchar ures[];
      code = WinInetPost("/bot" + InpBotToken + "/" + method, headers, body, ures);
      if(code == -1)
      {
         Print("SMC_Telegram: WinINet ", method, " failed (network)");
         g_waitUntil = TimeLocal() + 30;
         return false;
      }
      response = ArraySize(ures) > 0 ? CharArrayToString(ures, 0, WHOLE_ARRAY, CP_UTF8) : "";
   }
   else
   {
      static bool warned = false;
      if(InpUseWinInet && !warned) { warned = true; Print("SMC_Telegram: DLL imports not allowed -> using WebRequest (broken in build 6361)"); }
      char data[]; ArrayResize(data, ArraySize(body));
      for(int i = 0; i < ArraySize(body); i++) data[i] = (char)body[i];
      char res[]; string resHeaders;
      ResetLastError();
      code = WebRequest("POST", "https://api.telegram.org/bot" + InpBotToken + "/" + method, headers, 15000, data, res, resHeaders);
      if(code == -1)
      {
         int e = GetLastError();
         Print("SMC_Telegram: WebRequest failed ", e, e == 4014 ? " -> allow https://api.telegram.org in Tools > Options > Expert Advisors" : "");
         g_waitUntil = TimeLocal() + 10;
         return false;
      }
      response = CharArrayToString(res, 0, WHOLE_ARRAY, CP_UTF8);
   }
   if(code == 429) { g_waitUntil = TimeLocal() + (datetime)(JsonInt(response, "retry_after") + 1); Print("SMC_Telegram: rate limited, waiting"); return false; }
   if(code != 200)
   {
      // editing with identical content is not an error for us
      if(StringFind(response, "message is not modified") >= 0) return true;
      Print("SMC_Telegram: ", method, " HTTP ", code, " ", response);
      g_waitUntil = TimeLocal() + 30;                            // network / server problem: back off
      return false;
   }
   Print("SMC_Telegram: ", method, " ok");
   return true;
}
//+------------------------------------------------------------------+
