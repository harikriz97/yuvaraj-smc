//+------------------------------------------------------------------+
//|                                                H4_Sweep_BG.mq5   |
//|  Last 4H sweep confirmed by a CLOSED 1-minute candle.            |
//|  Reference = previous (closed) 4H candle high / low.             |
//|  Bullish: price trades below prev 4H LOW, then a 1-min candle    |
//|           fully CLOSES back above it  -> light green background  |
//|  Bearish: price trades above prev 4H HIGH, then a 1-min candle   |
//|           fully CLOSES back below it  -> light red background    |
//|  Background runs from the sweep 1-min candle to now. IST times.  |
//+------------------------------------------------------------------+
#property copyright "Yuvaraj SMC"
#property version   "1.10"
#property description "Last 4H sweep (1-min close confirmation) background: light green bullish / light red bearish"
#property indicator_chart_window
#property indicator_buffers 0
#property indicator_plots   0

input int   InpLookbackH4 = 30;                 // 4H candles to scan (30 = 5 days)
input color InpBullBg     = C'222,246,228';     // Bullish background (light green)
input color InpBearBg     = C'255,226,226';     // Bearish background (light red)
input color InpBullLine   = C'46,160,90';       // Bullish swept level line / text
input color InpBearLine   = C'220,70,70';       // Bearish swept level line / text
input bool  InpShowLabel  = true;               // Show info label
input double InpTolSpreads = 2.0;               // 1M close within this many spreads beyond the level = still a sweep

#define PFX "H4SBG_"
string g_mon[12] = {"Jan","Feb","Mar","Apr","May","Jun","Jul","Aug","Sep","Oct","Nov","Dec"};

long ISTOffset()
{
   long off = (long)(TimeTradeServer() - TimeGMT());
   off = (long)MathRound(off / 1800.0) * 1800;
   return 19800 - off;
}

string IST(datetime serverT)
{
   MqlDateTime s; TimeToStruct((datetime)(serverT + ISTOffset()), s);
   return StringFormat("%d %s %02d:%02d IST", s.day, g_mon[s.mon - 1], s.hour, s.min);
}

int OnInit()
{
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
void Update()
{
   MqlRates h4[], m1[];
   ArraySetAsSeries(h4, false);
   ArraySetAsSeries(m1, false);
   int n = CopyRates(_Symbol, PERIOD_H4, 0, InpLookbackH4, h4);
   if(n < 2) return;
   int m = CopyRates(_Symbol, PERIOD_M1, h4[1].time, TimeCurrent(), m1);
   if(m < 2) return;

   int lastClosed = m - 1;
   if(m1[lastClosed].time + 60 > TimeCurrent()) lastClosed--;     // skip forming 1-min candle

   int  k = 1;
   bool doneL = false, doneH = false;     // first 1M close beyond each level per 4H candle
   datetime evLeg = 0;                    // 4H candle in which the sweep happened

   bool   found = false, bull = false;
   datetime evTime = 0, refTime = 0;
   double level = 0, extreme = 0, evClose = 0;

   for(int j = 0; j <= lastClosed; j++)
   {
      datetime t = m1[j].time;
      while(k + 1 < n && t >= h4[k + 1].time) { k++; doneL = doneH = false; }   // new 4H candle
      if(t < h4[k].time) continue;

      double pl = h4[k - 1].low, ph = h4[k - 1].high;

      // sweep = a 1M candle CLOSES beyond the prev 4H level
      //   close below prev low  -> BULLISH sweep,  close above prev high -> BEARISH sweep
      if(!doneL && m1[j].close < pl)
      { doneL = true; found = true; bull = true; evTime = t; refTime = h4[k - 1].time; evLeg = h4[k].time;
        level = pl; extreme = m1[j].low; evClose = m1[j].close; }
      if(!doneH && m1[j].close > ph)
      { doneH = true; found = true; bull = false; evTime = t; refTime = h4[k - 1].time; evLeg = h4[k].time;
        level = ph; extreme = m1[j].high; evClose = m1[j].close; }
   }

   // background only while the sweep's own 4H candle is still running
   if(found && evLeg < h4[n - 1].time) found = false;

   // "swept to" = deepest point of the whole sweep move (rest of that 4H candle after the sweep)
   if(found)
      for(int j = 0; j <= lastClosed; j++)
      {
         if(m1[j].time < evTime) continue;
         if(m1[j].time >= evLeg + PeriodSeconds(PERIOD_H4)) break;
         extreme = bull ? MathMin(extreme, m1[j].low) : MathMax(extreme, m1[j].high);
      }

   ObjectsDeleteAll(0, PFX);
   if(!found) { ChartRedraw(); return; }

   datetime t2 = TimeCurrent() + PeriodSeconds(PERIOD_H4) * 3;   // extend into the future

   // background band (huge price range so it fills the whole chart height)
   string bg = PFX + "bg";
   ObjectCreate(0, bg, OBJ_RECTANGLE, 0, evTime, 0.0, t2, level * 10.0);
   ObjectSetInteger(0, bg, OBJPROP_COLOR, bull ? InpBullBg : InpBearBg);
   ObjectSetInteger(0, bg, OBJPROP_FILL, true);
   ObjectSetInteger(0, bg, OBJPROP_BACK, true);
   ObjectSetInteger(0, bg, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, bg, OBJPROP_HIDDEN, true);
   ObjectSetString(0, bg, OBJPROP_TOOLTIP, "\n");

   // swept level (from the reference 4H candle)
   string ln = PFX + "lvl";
   ObjectCreate(0, ln, OBJ_TREND, 0, refTime, level, t2, level);
   ObjectSetInteger(0, ln, OBJPROP_COLOR, bull ? InpBullLine : InpBearLine);
   ObjectSetInteger(0, ln, OBJPROP_STYLE, STYLE_DOT);
   ObjectSetInteger(0, ln, OBJPROP_RAY_RIGHT, false);
   ObjectSetInteger(0, ln, OBJPROP_BACK, true);
   ObjectSetInteger(0, ln, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, ln, OBJPROP_HIDDEN, true);

   if(InpShowLabel)
   {
      int dg = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
      // MT5 labels hold max 63 chars -> two lines
      string l1 = (bull ? "BULLISH sweep  " : "BEARISH sweep  ") + IST(evTime + 60) +
                  "  (1m close " + DoubleToString(evClose, dg) + ")";
      string l2 = (bull ? "prev 4H low " : "prev 4H high ") + DoubleToString(level, dg) +
                  "  |  swept to " + DoubleToString(extreme, dg);
      Label(PFX + "lbl1", l1, 22, 10, "Arial Bold", bull ? InpBullLine : InpBearLine);
      Label(PFX + "lbl2", l2, 40, 9,  "Arial",      bull ? InpBullLine : InpBearLine);
   }
   ChartRedraw();
}

void Label(string name, string txt, int y, int size, string font, color c)
{
   ObjectCreate(0, name, OBJ_LABEL, 0, 0, 0);
   ObjectSetInteger(0, name, OBJPROP_CORNER, CORNER_LEFT_UPPER);
   ObjectSetInteger(0, name, OBJPROP_XDISTANCE, 8);
   ObjectSetInteger(0, name, OBJPROP_YDISTANCE, y);
   ObjectSetString(0, name, OBJPROP_TEXT, txt);
   ObjectSetString(0, name, OBJPROP_FONT, font);
   ObjectSetInteger(0, name, OBJPROP_FONTSIZE, size);
   ObjectSetInteger(0, name, OBJPROP_COLOR, c);
   ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, name, OBJPROP_HIDDEN, true);
}
//+------------------------------------------------------------------+
