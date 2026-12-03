//+------------------------------------------------------------------+
//|                                               SMC_Strategy.mq5   |
//|  Yuvaraj SMC strategy (alert/drawing only - NO trading)           |
//|  1) 4H sweep: prev 4H high/low taken, confirmed by a CLOSED 1M    |
//|     candle back inside                                           |
//|  2) 15M OB+FVG in sweep direction (naked OB, body < 50% of range,|
//|     fresh: untouched until the sweep), then first touch.          |
//|     Valid = no candle has closed beyond the OB candle since it    |
//|     formed (one close beyond = invalid).                          |
//|     OB must have been reached by the sweep leg. Drawn extended.   |
//|  3) A 5M candle closes beyond the OB (above for buy, below sell)  |
//|  4) 1M CISD after that -> ENTRY                                   |
//|  All times shown in IST.                                          |
//+------------------------------------------------------------------+
#property copyright "Yuvaraj SMC"
#property version   "1.00"
#property description "4H sweep -> 15M OB+FVG touch -> 5M close -> 1M CISD entry (alerts + drawings only)"
#property indicator_chart_window
#property indicator_buffers 0
#property indicator_plots   0

input group "Scan"
input int   InpLookbackH4 = 30;                  // 4H candles to scan for sweeps
input int   InpBarsH1     = 200;                 // 1H bars for OB search
input int   InpBarsM15    = 600;                 // 15M bars for OB search
input group "Colours"
input color InpBullColor  = C'33,150,243';       // Bullish OB / CISD (blue)
input color InpBearColor  = C'255,152,0';        // Bearish OB / CISD (orange)
input color InpBuyColor   = C'8,153,129';        // Buy entry
input color InpSellColor  = C'242,54,69';        // Sell entry
input color InpPanelColor = C'40,45,60';         // Status text
input color InpProfitFill = C'196,236,214';      // Position: profit zone (light green)
input color InpLossFill   = C'246,206,210';      // Position: loss zone (light red)
input group "Sweep"
input double InpTolSpreads = 2.0;               // 1M close within this many spreads beyond the level = still a sweep

input group "Entry (1M OB)"
input double InpBufPct    = 10.0;               // SL buffer beyond the 15M OB: % of the 15M OB size
input double InpBufSpread = 3.0;                // SL buffer: PLUS this many spreads (sell SL triggers on Ask)
input double InpRR        = 2.0;                // Target = RR x risk (1:2)

input group "Alerts"
input bool  InpAlerts     = false;               // MT5 popup alert (with sound) at each step
input bool  InpPush       = false;               // Also send mobile push notification

#define PFX "SMCS_"
string g_mon[12] = {"Jan","Feb","Mar","Apr","May","Jun","Jul","Aug","Sep","Oct","Nov","Dec"};
string g_done[];          // alert keys already fired
bool   g_first = true;    // first pass: don't alert history
string g_dbg   = "";      // DEBUG
datetime g_key = 0;       // current sweep id (published for Telegram EA)
datetime g_legStart = 0;  // start of the 4H candle in which the sweep happened
bool     g_bull     = false; // direction of the current sweep
datetime g_evT      = 0;     // 1M candle of the current sweep
int      g_eState   = 0;     // trade plan for the EA (see Publish)
double   g_ePrice = 0, g_eSL = 0, g_eTP = 0;
MqlRates g_m1[];          // closed M1 bars used for OB touch checks
int      g_m1n = 0;

double MinLowM1(datetime from)
{
   double v = DBL_MAX;
   for(int j = g_m1n - 1; j >= 0 && g_m1[j].time >= from; j--) v = MathMin(v, g_m1[j].low);
   return v;
}
double MaxHighM1(datetime from)
{
   double v = -DBL_MAX;
   for(int j = g_m1n - 1; j >= 0 && g_m1[j].time >= from; j--) v = MathMax(v, g_m1[j].high);
   return v;
}

struct OBZone { datetime t; datetime conf; datetime touch; double top, bot; bool ok; };

// first closed M1 bar (from 'from') whose range reaches the OB; 0 if none
datetime FirstTouchM1(datetime from, bool bull, double top, double bot)
{
   for(int j = 0; j < g_m1n; j++)
   {
      if(g_m1[j].time < from) continue;
      if(bull ? (g_m1[j].low <= top) : (g_m1[j].high >= bot)) return g_m1[j].time;
   }
   return 0;
}

//+------------------------------------------------------------------+
long ISTOffset()
{
   long off = (long)(TimeTradeServer() - TimeGMT());
   off = (long)MathRound(off / 1800.0) * 1800;
   return 19800 - off;
}
string IST(datetime serverT, bool withDate = false)
{
   MqlDateTime s; TimeToStruct((datetime)(serverT + ISTOffset()), s);
   if(withDate) return StringFormat("%d %s %02d:%02d IST", s.day, g_mon[s.mon - 1], s.hour, s.min);
   return StringFormat("%02d:%02d IST", s.hour, s.min);
}
string P(double v) { return DoubleToString(v, (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS)); }

//+------------------------------------------------------------------+
int OnInit()
{
   // ask the terminal to build all timeframes we use
   iBars(_Symbol, PERIOD_M1); iBars(_Symbol, PERIOD_M5); iBars(_Symbol, PERIOD_M15);
   iBars(_Symbol, PERIOD_H1); iBars(_Symbol, PERIOD_H4);
   EventSetTimer(5);
   Update();
   return INIT_SUCCEEDED;
}
void OnDeinit(const int reason)
{
   EventKillTimer();
   ObjectsDeleteAll(0, PFX);
   ChartRedraw();
}
int OnCalculate(const int rates_total, const int prev_calculated, const int begin, const double &price[])
{
   static datetime last = 0;
   datetime t = iTime(_Symbol, PERIOD_M1, 0);
   if(t != last) { last = t; Update(); }
   return rates_total;
}
void OnTimer() { Update(); }

//+------------------------------------------------------------------+
void Notify(string key, string msg)
{
   for(int i = 0; i < ArraySize(g_done); i++) if(g_done[i] == key) return;
   int n = ArraySize(g_done); ArrayResize(g_done, n + 1); g_done[n] = key;
   if(g_first) return;
   if(InpAlerts) Alert(msg);
   if(InpPush)   SendNotification(msg);
}

//+------------------------------------------------------------------+
// Robust copy of another timeframe from inside an indicator
int CopyTF(ENUM_TIMEFRAMES tf, int bars, MqlRates &r[])
{
   ResetLastError();
   iBars(_Symbol, tf);                                   // kick history build for this TF
   int cnt = CopyRates(_Symbol, tf, 0, bars, r);
   if(cnt <= 0)                                          // fallback: by date range
   {
      datetime from = TimeCurrent() - (datetime)((long)bars * PeriodSeconds(tf) * 2);
      cnt = CopyRates(_Symbol, tf, from, TimeCurrent(), r);
   }
   if(cnt <= 0)                                          // last resort: build from M1/M5 data
      cnt = BuildFromLower(tf, bars, r);
   return cnt;
}

// Aggregate lower-timeframe bars (M5) into tf bars aligned to server time
int BuildFromLower(ENUM_TIMEFRAMES tf, int bars, MqlRates &out[])
{
   int per = PeriodSeconds(tf);
   MqlRates s[]; ArraySetAsSeries(s, false);
   datetime from = TimeCurrent() - (datetime)((long)bars * per * 2);
   int n = CopyRates(_Symbol, PERIOD_M5, from, TimeCurrent(), s);
   if(n <= 0) n = CopyRates(_Symbol, PERIOD_M1, TimeCurrent() - (datetime)((long)MathMin(bars, 100) * per * 2), TimeCurrent(), s);
   if(n <= 0) return -1;
   return BuildFromM1(tf, s, n, out);
}

// Aggregate already-loaded M1 bars into tf bars
int BuildFromM1(ENUM_TIMEFRAMES tf, const MqlRates &s[], int n, MqlRates &out[])
{
   int per = PeriodSeconds(tf);
   ArraySetAsSeries(out, false);
   ArrayResize(out, 0);
   int c = -1;
   for(int i = 0; i < n; i++)
   {
      datetime bt = s[i].time - (s[i].time % per);
      if(c < 0 || out[c].time != bt)
      {
         c++; ArrayResize(out, c + 1);
         out[c].time = bt; out[c].open = s[i].open; out[c].high = s[i].high;
         out[c].low = s[i].low; out[c].close = s[i].close;
      }
      else
      {
         out[c].high  = MathMax(out[c].high, s[i].high);
         out[c].low   = MathMin(out[c].low,  s[i].low);
         out[c].close = s[i].close;
      }
   }
   return c + 1;
}

//+------------------------------------------------------------------+
// Find best valid OB of direction on tf, confirmed before 'confLimit'
bool FindOB(ENUM_TIMEFRAMES tf, int bars, bool bull, datetime confLimit, double ext, OBZone &best)
{
   MqlRates r[]; ArraySetAsSeries(r, false);
   int cnt = CopyTF(tf, bars, r);
   g_dbg += StringFormat(" %s:%d e%d", StringSubstr(EnumToString(tf), 7), cnt, GetLastError());
   if(cnt < 10) return false;
   int nFvg = 0, nCand = 0, nValid = 0;
   int per  = PeriodSeconds(tf);
   int last = cnt - 1;
   if(r[last].time + per > TimeCurrent()) last--;            // closed bars only
   best.ok = false;

   for(int i = 5; i <= last; i++)
   {
      // OB + FVG together (Naked OB only):
      //  OB candle (i-2): ANY colour, BODY < 50% of its high-low range
      //  next candle (i-1): displacement closing beyond the OB candle
      //  FVG right after the OB: candle i leaves a gap to the OB candle
      int ks[3]; int nk = 0;
      double rng  = r[i-2].high - r[i-2].low;
      bool   smallBody = rng > 0 && MathAbs(r[i-2].open - r[i-2].close) < 0.5 * rng;
      if(bull)
      {
         if(!((r[i].low - r[i-2].high > 0) && (r[i-1].open < r[i-1].close))) continue;
         if(r[i-1].close > r[i-2].high && smallBody) ks[nk++] = i - 2;
      }
      else
      {
         if(!((r[i-2].low - r[i].high > 0) && (r[i-1].open > r[i-1].close))) continue;
         if(r[i-1].close < r[i-2].low && smallBody) ks[nk++] = i - 2;
      }

      nFvg++;
      for(int q = 0; q < nk; q++)
      {
         int k = ks[q];
         nCand++;                       // OBs formed before OR after the sweep are allowed
         double top = r[k].high, bot = r[k].low;

         // invalid as soon as price goes THROUGH the OB (even a wick beyond its far edge)
         bool valid = true;
         for(int j = i + 1; j <= last; j++)
            if(bull ? (r[j].low < bot) : (r[j].high > top)) { valid = false; break; }
         // also check the forming 15M candle with closed 1M bars
         if(valid && bull  && MinLowM1(r[last].time + per)  < bot) valid = false;
         if(valid && !bull && MaxHighM1(r[last].time + per) > top) valid = false;
         if(!valid) continue;

         // FRESH: from OB formation until the sweep move, price may touch the FVG but NOT the OB
         bool fresh = true;
         for(int j = i + 1; j <= last && r[j].time < g_legStart; j++)
            if(bull ? (r[j].low <= top) : (r[j].high >= bot)) { fresh = false; break; }
         if(!fresh) continue;
         nValid++;

         // price must have TOUCHED the OB after it was formed (and within the sweep move or later)
         // only OBs that already EXISTED (FVG confirmed) when the 4H sweep happened
         if(r[i].time + per > g_evT + 60) continue;
         datetime from = MathMax(r[i].time + per, g_legStart);
         datetime touchT = FirstTouchM1(from, bull, top, bot);
         if(touchT == 0) continue;

         if(!best.ok || (bull ? top > best.top : bot < best.bot))
         { best.ok = true; best.t = r[k].time; best.conf = r[i].time + per; best.touch = touchT; best.top = top; best.bot = bot; }
      }
   }
   g_dbg += StringFormat("/f%d c%d v%d", nFvg, nCand, nValid);
   return best.ok;
}

//+------------------------------------------------------------------+
void Update()
{
   g_eState = 0; g_ePrice = g_eSL = g_eTP = 0;
   datetime now = TimeCurrent();
   MqlRates h4[], m1[], m5[];
   ArraySetAsSeries(h4, false); ArraySetAsSeries(m1, false); ArraySetAsSeries(m5, false);
   int n = CopyRates(_Symbol, PERIOD_H4, 0, InpLookbackH4, h4);
   if(n < 3) return;
   int m = CopyRates(_Symbol, PERIOD_M1, h4[1].time, now, m1);
   if(m < 5) return;
   int lastM1 = m - 1;
   if(m1[lastM1].time + 60 > now) lastM1--;

   // ---------- 1) 4H sweep (1M close confirmation) ----------
   // SWEEP = a 1M candle CLOSES BEYOND the previous 4H level (liquidity taken):
   //   close above prev 4H HIGH -> BEARISH sweep (sell setup)
   //   close below prev 4H LOW  -> BULLISH sweep (buy setup)
   // The first such 1M close in a 4H candle is the sweep time for that side.
   int k = 1; bool doneL = false, doneH = false;
   bool found = false, bull = false; datetime evT = 0; double lvl = 0, ext = 0;
   for(int j = 0; j <= lastM1; j++)
   {
      datetime t = m1[j].time;
      while(k + 1 < n && t >= h4[k + 1].time) { k++; doneL = doneH = false; }
      if(t < h4[k].time) continue;
      double pl = h4[k - 1].low, ph = h4[k - 1].high;
      if(!doneL && m1[j].close < pl)
      { doneL = true; found = true; bull = true;  evT = t; lvl = pl; ext = m1[j].low;  g_legStart = h4[k].time; }
      if(!doneH && m1[j].close > ph)
      { doneH = true; found = true; bull = false; evT = t; lvl = ph; ext = m1[j].high; g_legStart = h4[k].time; }
   }
   // a sweep is active only inside its own 4H candle. From the previous 4H candle it is kept
   // ONLY if its trade was already filled (so a running / finished trade stays on the chart).
   if(found && g_legStart < h4[n - 1].time - PeriodSeconds(PERIOD_H4)) found = false;
   bool stale = found && g_legStart < h4[n - 1].time;
   // keep closed M1 bars for OB touch checks
   g_m1n = lastM1 + 1;
   ArrayResize(g_m1, g_m1n);
   if(g_m1n > 0) ArrayCopy(g_m1, m1, 0, 0, g_m1n);

   ObjectsDeleteAll(0, PFX);
   if(!found) { g_key = 0; Panel("1) 4H sweep: none yet", "", "", ""); g_first = false; ChartRedraw(); return; }

   string dir  = bull ? "BULLISH" : "BEARISH";
   string key  = IntegerToString((long)evT);
   g_key = evT; g_bull = bull; g_evT = evT;
   datetime evClose = evT + 60;
   string s1 = "1) 4H sweep: " + dir + " " + IST(evClose, true) + " " + (bull ? "L " : "H ") + P(lvl) + " [OK]";
   Notify("S" + key, _Symbol + " " + dir + " 4H sweep " + IST(evClose, true) + " | prev 4H " + (bull ? "low " : "high ") + P(lvl));

   // ---------- 2) OB: 15M OB+FVG only ----------
   OBZone ob; string obTf = "";
   g_dbg = "ext=" + P(ext) + " lim=" + IST(evClose);
   if(FindOB(PERIOD_M15, InpBarsM15, bull, evClose, ext, ob)) obTf = "15M";      // 15M only (1H skipped)

   if(obTf == "")
   {
      if(stale) { NoneYet(); return; }
      Panel(s1, "2) 15M OB+FVG touch: waiting", "", "");
      g_first = false; ChartRedraw(); return;
   }
   string s2 = "2) OB touch " + IST(ob.touch) + ": " + obTf + " " + P(ob.bot) + "-" + P(ob.top) + " [OK]";
   DrawOB(ob, obTf, bull);
   Notify("O" + key, _Symbol + " " + obTf + (bull ? " bullish" : " bearish") + " OB " + P(ob.bot) + " - " + P(ob.top));

   // ---------- 3) 5M close beyond OB ----------
   int c5 = CopyRates(_Symbol, PERIOD_M5, evT - 300, now, m5);
   if(c5 <= 0) c5 = BuildFromM1(PERIOD_M5, m1, m, m5);
   datetime t5 = 0; double close5 = 0; datetime bar5 = 0;
   for(int j = 0; j < c5; j++)
   {
      if(m5[j].time + 300 > now) break;                    // not closed
      // must close AFTER the sweep, after the OB formed AND after price touched the OB
      // (OB candle must have closed; the FVG may confirm later)
      if(m5[j].time + 300 <= MathMax(evClose, MathMax(ob.t + PeriodSeconds(PERIOD_M15), ob.touch))) continue;
      if(bull ? (m5[j].close > ob.top) : (m5[j].close < ob.bot))
      { t5 = m5[j].time + 300; close5 = m5[j].close; bar5 = m5[j].time; break; }
   }
   if(t5 == 0)
   {
      if(stale) { NoneYet(); return; }
      Panel(s1, s2, "3) 5M close " + (bull ? "above " + P(ob.top) : "below " + P(ob.bot)) + ": waiting", "4) 1M OB entry: -");
      g_first = false; ChartRedraw(); return;
   }
   string s3 = "3) 5M close " + (bull ? "above" : "below") + " OB: " + IST(t5) + " @ " + P(close5) + " [OK]";
   Mark(PFX + "m5", bar5, close5, bull ? InpBullColor : InpBearColor, "5M close");
   Notify("5" + key, _Symbol + " 5M closed " + (bull ? "above" : "below") + " " + obTf + " OB at " + IST(t5) + " @ " + P(close5));

   // ---------- 4) 1M OB entry ----------
   // Entry OB = 1M OB+FVG formed BEFORE the 5M close (between the 15M OB touch and the 5M close),
   // the most EXTREME one (closest to the 15M OB) -> small SL.
   // Entry only AFTER the 5M close: limit at that 1M OB edge (BUY at its high / SELL at its low).
   // SL = beyond the 15M OB + small buffer. TP = RR x risk (1:2).
   // A 1M close beyond the 1M OB's far edge (before fill) kills that 1M OB.
   bool   entry = false, pending = false;
   datetime eBar = 0, obT = 0;
   double ePrice = 0, sl = 0, tp = 0, oTop = 0, oBot = 0;
   double spr = SymbolInfoInteger(_Symbol, SYMBOL_SPREAD) * SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   // candidates: 1M OB+FVG formed from the 15M OB candle up to the 5M close
   int cand[]; int nc = 0;
   for(int i = 2; i <= lastM1; i++)
   {
      if(m1[i-2].time < ob.t) continue;                         // from the 15M OB candle onwards
      if(m1[i].time + 60 > t5) break;                           // confirmed before / at the 5M close
      double rng = m1[i-2].high - m1[i-2].low;
      if(rng <= 0 || MathAbs(m1[i-2].open - m1[i-2].close) >= 0.5 * rng) continue;        // body < 50%
      bool isOB = bull ? (m1[i].low > m1[i-2].high && m1[i-1].close > m1[i-2].high && m1[i-1].close > m1[i-1].open)
                       : (m1[i].high < m1[i-2].low && m1[i-1].close < m1[i-2].low && m1[i-1].close < m1[i-1].open);
      if(isOB) { ArrayResize(cand, nc + 1); cand[nc++] = i - 2; }
   }
   // try the most extreme first; skip one that died (1M close beyond its far edge) before being filled
   bool used[]; ArrayResize(used, nc); ArrayInitialize(used, false);
   for(int pass = 0; pass < nc && !entry && !pending; pass++)
   {
      int b = -1;
      for(int q = 0; q < nc; q++)
         if(!used[q] && (b < 0 || (bull ? m1[cand[q]].low < m1[cand[b]].low : m1[cand[q]].high > m1[cand[b]].high))) b = q;
      used[b] = true;
      int k = cand[b];
      double top = m1[k].high, bot = m1[k].low;
      double e   = bull ? top : bot;

      // fill: first 1M bar after the 5M close reaching the entry
      int fj = -1;
      for(int j = 0; j <= lastM1; j++)
      {
         if(m1[j].time < t5) continue;
         if(bull ? (m1[j].low <= e) : (m1[j].high >= e)) { fj = j; break; }
      }
      // dead before the fill (or until now if not filled)?
      bool dead = false;
      int  upto = (fj >= 0) ? fj - 1 : lastM1;
      for(int j = k + 3; j <= upto && !dead; j++)
         if(bull ? (m1[j].close < bot) : (m1[j].close > top)) dead = true;
      if(dead) continue;

      oTop = top; oBot = bot; obT = m1[k].time; ePrice = e;
      double buf = InpBufPct / 100.0 * (ob.top - ob.bot) + InpBufSpread * spr;   // OB % + spread cushion
      sl = bull ? ob.bot - buf : ob.top + buf;                  // beyond the 15M OB
      tp = bull ? ePrice + InpRR * (ePrice - sl) : ePrice - InpRR * (sl - ePrice);
      if(fj >= 0) { entry = true; eBar = m1[fj].time; }
      else pending = true;
   }

   // fallback: no usable 1M OB before the 5M close -> first 1M OB+FVG that forms AFTER the 5M close
   for(int i = 2; i <= lastM1 && !entry && !pending; i++)
   {
      if(m1[i-2].time < t5) continue;
      double rng = m1[i-2].high - m1[i-2].low;
      if(rng <= 0 || MathAbs(m1[i-2].open - m1[i-2].close) >= 0.5 * rng) continue;        // body < 50%
      bool isOB = bull ? (m1[i].low > m1[i-2].high && m1[i-1].close > m1[i-2].high && m1[i-1].close > m1[i-1].open)
                       : (m1[i].high < m1[i-2].low && m1[i-1].close < m1[i-2].low && m1[i-1].close < m1[i-1].open);
      if(!isOB) continue;
      double top = m1[i-2].high, bot = m1[i-2].low, e = bull ? top : bot;
      int fj = -1; bool dead = false;
      for(int j = i + 1; j <= lastM1; j++)
      {
         if(bull ? (m1[j].low <= e) : (m1[j].high >= e)) { fj = j; break; }
         if(bull ? (m1[j].close < bot) : (m1[j].close > top)) { dead = true; break; }
      }
      if(dead) continue;
      oTop = top; oBot = bot; obT = m1[i-2].time; ePrice = e;
      double buf = InpBufPct / 100.0 * (ob.top - ob.bot) + InpBufSpread * spr;   // OB % + spread cushion
      sl = bull ? ob.bot - buf : ob.top + buf;                  // beyond the 15M OB
      tp = bull ? ePrice + InpRR * (ePrice - sl) : ePrice - InpRR * (sl - ePrice);
      if(fj >= 0) { entry = true; eBar = m1[fj].time; }
      else pending = true;
   }

   // ---------- 5) trade outcome: first 1M bar after the fill that hits SL or TP ----------
   int outcome = 0; datetime xBar = 0;                  // +1 TP, -1 SL, 0 running
   if(entry)
   {
      bool after = false;
      for(int j = 0; j <= lastM1; j++)
      {
         if(m1[j].time == eBar) { after = true; continue; }
         if(!after) continue;
         // chart is Bid: a SELL closes on Ask (= Bid + spread), a BUY closes on Bid
         double sp = m1[j].spread * SymbolInfoDouble(_Symbol, SYMBOL_POINT);
         bool hitSL = bull ? (m1[j].low <= sl)  : (m1[j].high + sp >= sl);
         bool hitTP = bull ? (m1[j].high >= tp) : (m1[j].low + sp <= tp);
         if(hitSL) { outcome = -1; xBar = m1[j].time; break; }          // both in one bar -> count as SL
         if(hitTP) { outcome = +1; xBar = m1[j].time; break; }
      }
   }

   if(stale && !entry) { NoneYet(); return; }          // 4H candle over and no trade -> setup expired

   string s4, s5 = "";
   if(entry || pending)
   {
      g_eState = pending ? 1 : (outcome != 0 ? 3 : 2);
      g_ePrice = ePrice; g_eSL = sl; g_eTP = tp;
      if(entry) DrawPosition(eBar, ePrice, sl, tp, bull, outcome, xBar);
      else      DrawTrade(obT, oTop, oBot, ePrice, sl, tp, bull, 0);
      if(entry)
      {
         s4 = "4) ENTRY " + (bull ? "BUY " : "SELL ") + P(ePrice) + " SL " + P(sl) + " TP " + P(tp) + " " + IST(eBar);
         Notify("E" + key, "ENTRY " + (bull ? "BUY " : "SELL ") + _Symbol + " @ " + P(ePrice) + " SL " + P(sl) + " TP " + P(tp) +
                " " + IST(eBar, true));
         if(outcome != 0)
         {
            double r = outcome > 0 ? InpRR : -1.0;
            s5 = "5) RESULT: " + (outcome > 0 ? "TP hit " : "SL hit ") + (r > 0 ? "+" : "") + DoubleToString(r, 1) + "R  " + IST(xBar + 60);
            LogTrade(bull, obTf, eBar, ePrice, sl, tp, xBar + 60, outcome > 0 ? tp : sl, outcome > 0 ? "TP" : "SL", r);
         }
         else s5 = "5) Trade running...";
      }
      else
         s4 = "4) 1M OB: " + (bull ? "BUY limit " : "SELL limit ") + P(ePrice) + " SL " + P(sl) + " (waiting)";
   }
   else
      s4 = "4) 1M OB entry: waiting for a 1M OB+FVG";

   Panel(s1, s2, s3, s4, s5);
   g_first = false;
   ChartRedraw();
}

// no active setup: clear drawings and show the idle panel
void NoneYet()
{
   ObjectsDeleteAll(0, PFX);
   g_key = 0;
   Panel("1) 4H sweep: none yet (waiting in this 4H candle)", "", "", "");
   g_first = false;
   ChartRedraw();
}

//+------------------------------------------------------------------+
// Publish progress for the Telegram EA: SMCS_<symbol>_key / _step
// per CHART (two charts of one symbol must not overwrite each other)
void Publish(datetime key, int step)
{
   string b = "SMCS_" + _Symbol + "_" + IntegerToString(ChartID()) + "_";
   GlobalVariableSet(b + "key",  (double)key);
   GlobalVariableSet(b + "step", (double)step);
   GlobalVariableSet(b + "leg",  (double)(key == 0 ? 0 : g_legStart));   // 4H candle of the sweep
   GlobalVariableSet(b + "dir",  (double)(g_bull ? 1 : 0));
   GlobalVariableSet(b + "upd",  (double)TimeLocal());          // freshness stamp for the EA
   // trade plan for the EA: state 0 none, 1 pending limit, 2 already filled (history), 3 finished
   GlobalVariableSet(b + "es", (double)(key == 0 ? 0 : g_eState));
   GlobalVariableSet(b + "ep", g_ePrice);
   GlobalVariableSet(b + "sl", g_eSL);
   GlobalVariableSet(b + "tp", g_eTP);
}

void Panel(string a, string b, string c, string d, string e = "")
{
   int step = 0;
   if(StringFind(a, "[OK]") >= 0) step = 1;
   if(step == 1 && StringFind(b, "[OK]") >= 0) step = 2;
   if(step == 2 && StringFind(c, "[OK]") >= 0) step = 3;
   if(step == 3 && StringFind(d, "ENTRY") >= 0) step = 4;
   if(step == 4 && StringFind(e, "RESULT") >= 0) step = 5;
   Publish(g_key, step);

   string lines[5]; lines[0] = a; lines[1] = b; lines[2] = c; lines[3] = d; lines[4] = e;
   for(int i = 0; i < 5; i++)
   {
      if(lines[i] == "") continue;
      string n = PFX + "p" + IntegerToString(i);
      ObjectCreate(0, n, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, n, OBJPROP_CORNER, CORNER_LEFT_UPPER);
      ObjectSetInteger(0, n, OBJPROP_XDISTANCE, 8);
      ObjectSetInteger(0, n, OBJPROP_YDISTANCE, 62 + i * 16);
      ObjectSetString(0, n, OBJPROP_TEXT, StringSubstr(lines[i], 0, 63));
      ObjectSetString(0, n, OBJPROP_FONT, i >= 3 ? "Arial Bold" : "Arial");
      ObjectSetInteger(0, n, OBJPROP_FONTSIZE, 9);
      ObjectSetInteger(0, n, OBJPROP_COLOR, InpPanelColor);
      ObjectSetInteger(0, n, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, n, OBJPROP_HIDDEN, true);
   }
}

void Line(string n, datetime t1, double p1, datetime t2, double p2, color c, int style, int width, bool ray)
{
   ObjectCreate(0, n, OBJ_TREND, 0, t1, p1, t2, p2);
   ObjectSetInteger(0, n, OBJPROP_COLOR, c);
   ObjectSetInteger(0, n, OBJPROP_STYLE, style);
   ObjectSetInteger(0, n, OBJPROP_WIDTH, width);
   ObjectSetInteger(0, n, OBJPROP_RAY_RIGHT, ray);
   ObjectSetInteger(0, n, OBJPROP_BACK, false);
   ObjectSetInteger(0, n, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, n, OBJPROP_HIDDEN, true);
}

void Text(string n, datetime t, double p, string txt, color c, ENUM_ANCHOR_POINT anchor, int size = 8)
{
   ObjectCreate(0, n, OBJ_TEXT, 0, t, p);
   ObjectSetString(0, n, OBJPROP_TEXT, txt);
   ObjectSetString(0, n, OBJPROP_FONT, "Arial");
   ObjectSetInteger(0, n, OBJPROP_FONTSIZE, size);
   ObjectSetInteger(0, n, OBJPROP_COLOR, c);
   ObjectSetInteger(0, n, OBJPROP_ANCHOR, anchor);
   ObjectSetInteger(0, n, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, n, OBJPROP_HIDDEN, true);
}

// OB box: top, bottom and 50% lines, extended to the right
void DrawOB(OBZone &ob, string tf, bool bull)
{
   color c = bull ? InpBullColor : InpBearColor;
   datetime t2 = TimeCurrent() + PeriodSeconds(PERIOD_H4);
   Line(PFX + "obT", ob.t, ob.top, t2, ob.top, c, STYLE_SOLID, 2, true);
   Line(PFX + "obB", ob.t, ob.bot, t2, ob.bot, c, STYLE_SOLID, 2, true);
   Line(PFX + "obM", ob.t, (ob.top + ob.bot) / 2, t2, (ob.top + ob.bot) / 2, c, STYLE_DASH, 1, true);
   Line(PFX + "obL", ob.t, ob.top, ob.t, ob.bot, c, STYLE_SOLID, 2, false);
   Text(PFX + "obX", ob.t, ob.top, " " + tf + " OB " + IST(ob.t, true), c, ANCHOR_LEFT_LOWER);
}

void Mark(string n, datetime t, double p, color c, string txt)
{
   ObjectCreate(0, n, OBJ_ARROW, 0, t, p);
   ObjectSetInteger(0, n, OBJPROP_ARROWCODE, 252);   // check mark
   ObjectSetInteger(0, n, OBJPROP_COLOR, c);
   ObjectSetInteger(0, n, OBJPROP_WIDTH, 2);
   ObjectSetInteger(0, n, OBJPROP_ANCHOR, ANCHOR_BOTTOM);
   ObjectSetInteger(0, n, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, n, OBJPROP_HIDDEN, true);
   Text(n + "t", t, p, txt + " ", c, ANCHOR_RIGHT_LOWER);
}

void DrawCISD(datetime t1, datetime t2, double lvl, bool bull)
{
   color c = bull ? InpBullColor : InpBearColor;
   Line(PFX + "cisd", t1, lvl, t2, lvl, c, STYLE_SOLID, 2, false);
   Text(PFX + "cisdT", t1, lvl, "CISD ", c, bull ? ANCHOR_RIGHT_UPPER : ANCHOR_RIGHT_LOWER);
}

// TradingView-style Long/Short position: green box entry->TP, red box entry->SL.
// Extends with time while running; stops at the bar where SL/TP was hit and stays.
void DrawPosition(datetime t1, double e, double sl, double tp, bool bull, int outcome, datetime xBar)
{
   datetime t2 = (outcome != 0) ? xBar + 60 : TimeCurrent() + 60 * 15;
   string g = PFX + "posTP", r = PFX + "posSL";
   ObjectCreate(0, g, OBJ_RECTANGLE, 0, t1, e, t2, tp);
   ObjectSetInteger(0, g, OBJPROP_COLOR, InpProfitFill);
   ObjectSetInteger(0, g, OBJPROP_FILL, true);
   ObjectSetInteger(0, g, OBJPROP_BACK, true);
   ObjectSetInteger(0, g, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, g, OBJPROP_HIDDEN, true);
   ObjectCreate(0, r, OBJ_RECTANGLE, 0, t1, e, t2, sl);
   ObjectSetInteger(0, r, OBJPROP_COLOR, InpLossFill);
   ObjectSetInteger(0, r, OBJPROP_FILL, true);
   ObjectSetInteger(0, r, OBJPROP_BACK, true);
   ObjectSetInteger(0, r, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, r, OBJPROP_HIDDEN, true);
   Line(PFX + "posE", t1, e, t2, e, C'90,90,100', STYLE_SOLID, 1, false);

   Text(PFX + "posTPt", t1, tp, " Target " + P(tp) + "  (" + DoubleToString(InpRR, 1) + "R)", InpBuyColor,
        bull ? ANCHOR_LEFT_LOWER : ANCHOR_LEFT_UPPER);
   Text(PFX + "posSLt", t1, sl, " Stop " + P(sl), InpSellColor, bull ? ANCHOR_LEFT_UPPER : ANCHOR_LEFT_LOWER);
   Text(PFX + "posEt",  t1, e,  " " + (bull ? "LONG " : "SHORT ") + P(e), C'60,60,70', ANCHOR_LEFT_LOWER);
   if(outcome != 0)
      Text(PFX + "posRes", t2, outcome > 0 ? tp : sl,
           outcome > 0 ? " TP hit +" + DoubleToString(InpRR, 1) + "R" : " SL hit -1R",
           outcome > 0 ? InpBuyColor : InpSellColor, ANCHOR_LEFT, 9);
   DrawEntry(t1, e, bull);
}

// append a finished trade to MQL5\Files\SMC_trades.csv (once per trade)
void LogTrade(bool bull, string tf, datetime eT, double e, double sl, double tp, datetime xT, double xP, string res, double r)
{
   string gv = "SMCS_log_" + _Symbol + "_" + IntegerToString((long)eT);
   if(GlobalVariableCheck(gv)) return;
   int h = FileOpen("SMC_trades.csv", FILE_READ | FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_SHARE_READ | FILE_SHARE_WRITE, ',');
   if(h == INVALID_HANDLE) return;
   if(FileSize(h) == 0)
      FileWrite(h, "symbol", "side", "ob_tf", "entry_time_IST", "entry", "sl", "tp", "exit_time_IST", "exit", "result", "R");
   FileSeek(h, 0, SEEK_END);
   FileWrite(h, _Symbol, bull ? "LONG" : "SHORT", tf, IST(eT, true), P(e), P(sl), P(tp), IST(xT, true), P(xP), res, DoubleToString(r, 1));
   FileClose(h);
   GlobalVariableSet(gv, 1);
}

// 1M OB box + entry / SL / TP lines (+ arrow when filled)
void DrawTrade(datetime obT, double top, double bot, double e, double sl, double tp, bool bull, datetime fill)
{
   datetime t2 = TimeCurrent() + PeriodSeconds(PERIOD_H1);
   string b = PFX + "ob1";
   ObjectCreate(0, b, OBJ_RECTANGLE, 0, obT, top, t2, bot);
   ObjectSetInteger(0, b, OBJPROP_COLOR, bull ? InpBullColor : InpBearColor);
   ObjectSetInteger(0, b, OBJPROP_FILL, false);
   ObjectSetInteger(0, b, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, b, OBJPROP_HIDDEN, true);
   Line(PFX + "eL",  obT, e,  t2, e,  bull ? InpBuyColor : InpSellColor, STYLE_SOLID, 1, false);
   Line(PFX + "slL", obT, sl, t2, sl, InpSellColor, STYLE_DASH, 1, false);
   Line(PFX + "tpL", obT, tp, t2, tp, InpBuyColor,  STYLE_DASH, 1, false);
   Text(PFX + "eT",  t2, e,  " ENTRY " + P(e), bull ? InpBuyColor : InpSellColor, ANCHOR_LEFT);
   Text(PFX + "slT", t2, sl, " SL " + P(sl), InpSellColor, ANCHOR_LEFT);
   Text(PFX + "tpT", t2, tp, " TP " + P(tp) + " (1:" + DoubleToString(InpRR, 1) + ")", InpBuyColor, ANCHOR_LEFT);
   if(fill > 0) DrawEntry(fill, e, bull);
}

void DrawEntry(datetime t, double p, bool bull)
{
   string n = PFX + "entry";
   ObjectCreate(0, n, bull ? OBJ_ARROW_BUY : OBJ_ARROW_SELL, 0, t, p);
   ObjectSetInteger(0, n, OBJPROP_COLOR, bull ? InpBuyColor : InpSellColor);
   ObjectSetInteger(0, n, OBJPROP_WIDTH, 3);
   ObjectSetInteger(0, n, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, n, OBJPROP_HIDDEN, true);
   Text(PFX + "entryT", t, p, "  " + (bull ? "BUY " : "SELL ") + P(p) + "  " + IST(t + 60),
        bull ? InpBuyColor : InpSellColor, ANCHOR_LEFT, 9);
}
//+------------------------------------------------------------------+
