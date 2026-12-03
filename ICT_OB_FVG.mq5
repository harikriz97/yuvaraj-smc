//+------------------------------------------------------------------+
//|                                                 ICT_OB_FVG.mq5   |
//|  MT5 port of "Simple ICT Order Blocks and Fair Value Gaps"       |
//|  (TradingView, by Gowtham Kannakaje L)                            |
//|  - FVG: 3-candle gap, middle candle in gap direction             |
//|  - OB : Naked (1 candle back) / Covered (2-3 candles back)        |
//|  - Mitigation by Close or Wick, optional HTF FVG (2 timeframes)   |
//|  Works on closed bars only (no repaint).                          |
//+------------------------------------------------------------------+
#property copyright "Port for Yuvaraj SMC"
#property version   "1.00"
#property description "ICT Order Blocks & Fair Value Gaps (+ HTF FVG)"
#property indicator_chart_window
#property indicator_buffers 5
#property indicator_plots   1
#property indicator_label1  "OB Candle"
#property indicator_type1   DRAW_COLOR_CANDLES
#property indicator_color1  C'76,175,80',C'255,82,82'

enum ENUM_MIT { MIT_CLOSE = 0, // Close
                MIT_WICK  = 1  // Wick
              };

input group "General"
input ENUM_MIT InpMit        = MIT_CLOSE; // Mitigation Type
input bool     InpSimple     = true;      // Simple version (boxes not extended, no mitigation)
input bool     InpFill       = false;     // Fill boxes (off = outline only, like TradingView)
input int      InpMaxBars    = 1500;      // Bars to scan
input int      InpExtendBars = 15;        // Extend active boxes to the right (bars)

input group "Order Blocks"
input bool  InpShowOB      = false;             // Show OB Boxes
input bool  InpFillOB      = true;              // Fill OB boxes
input bool  InpDelOB       = true;              // Delete Mitigated Order Blocks
input color InpBullOBLine  = C'33,150,243';     // OB border: Bullish
input color InpBearOBLine  = C'255,152,0';      // OB border: Bearish
input color InpBullOBFill  = C'214,234,252';    // OB box: Bullish
input color InpBearOBFill  = C'255,231,200';    // OB box: Bearish
input bool  InpColorOB     = true;              // Colour OB Candles
input bool  InpStrategyRules = true;            // Use SMC strategy OB rules (body < 50%, FVG right after, any colour)
input color InpBullOBBar   = C'33,150,243';     // OB candle: Bullish (blue)
input color InpBearOBBar   = C'255,152,0';      // OB candle: Bearish (orange)
input color InpTextColor   = C'110,110,120';    // OB Text

input group "Fair Value Gap"
input bool  InpShowFVG     = true;              // Show FVG Boxes
input bool  InpDelFVG      = false;             // Delete Mitigated FVG
input color InpBullFVGLine = C'150,210,152';    // FVG border: Bullish
input color InpBearFVGLine = C'255,165,165';    // FVG border: Bearish
input color InpBullFVGFill = C'236,247,237';    // FVG box: Bullish
input color InpBearFVGFill = C'255,238,238';    // FVG box: Bearish

input group "HTF Fair Value Gap"
input bool            InpHTF1      = false;            // Show HTF1 FVG
input ENUM_TIMEFRAMES InpHTF1TF    = PERIOD_H1;        // HTF1
input bool            InpHTF2      = false;            // Show HTF2 FVG
input ENUM_TIMEFRAMES InpHTF2TF    = PERIOD_H4;        // HTF2
input int             InpHTFBars   = 300;              // HTF bars to scan
input color InpHTF1BullLine = C'76,175,80';  input color InpHTF1BullFill = C'236,247,237';
input color InpHTF1BearLine = C'255,82,82';  input color InpHTF1BearFill = C'255,238,238';
input color InpHTF2BullLine = C'33,149,243'; input color InpHTF2BullFill = C'232,243,254';
input color InpHTF2BearLine = C'255,153,0';  input color InpHTF2BearFill = C'255,245,230';

input group "Alerts"
input bool InpAlertOB  = false;   // Alert on new OB
input bool InpAlertFVG = false;   // Alert on new FVG
input bool InpPush     = false;   // Also send push notification

#define PFX "ICTOBFVG_"

double bO[], bH[], bL[], bC[], bClr[];
datetime g_lastBar = 0;
long     g_id      = 0;

struct Zone
{
   double top, bot;
   int    left;      // bar index of left edge
   int    created;   // bar index where confirmed
   int    mitBar;    // -1 = active
   bool   bull;
   bool   isOB;
   string txt;
};

//+------------------------------------------------------------------+
int OnInit()
{
   SetIndexBuffer(0, bO, INDICATOR_DATA);
   SetIndexBuffer(1, bH, INDICATOR_DATA);
   SetIndexBuffer(2, bL, INDICATOR_DATA);
   SetIndexBuffer(3, bC, INDICATOR_DATA);
   SetIndexBuffer(4, bClr, INDICATOR_COLOR_INDEX);
   PlotIndexSetInteger(0, PLOT_DRAW_TYPE, DRAW_COLOR_CANDLES);   // force, even if chart profile lost the style
   PlotIndexSetInteger(0, PLOT_LINE_STYLE, STYLE_SOLID);
   PlotIndexSetInteger(0, PLOT_LINE_WIDTH, 1);
   PlotIndexSetDouble(0, PLOT_EMPTY_VALUE, 0.0);
   PlotIndexSetInteger(0, PLOT_COLOR_INDEXES, 2);
   PlotIndexSetInteger(0, PLOT_LINE_COLOR, 0, InpBullOBBar);
   PlotIndexSetInteger(0, PLOT_LINE_COLOR, 1, InpBearOBBar);
   PlotIndexSetInteger(0, PLOT_SHOW_DATA, false);
   IndicatorSetString(INDICATOR_SHORTNAME, "ICT OB & FVG");
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   ObjectsDeleteAll(0, PFX);
   ChartRedraw();
}

//+------------------------------------------------------------------+
int OnCalculate(const int rates_total, const int prev_calculated,
                const datetime &time[], const double &open[], const double &high[],
                const double &low[], const double &close[], const long &tick_volume[],
                const long &volume[], const int &spread[])
{
   if(rates_total < 10) return 0;
   if(prev_calculated > 0 && time[rates_total - 1] == g_lastBar) return rates_total;
   bool live = (prev_calculated > 0);
   g_lastBar = time[rates_total - 1];

   ArrayInitialize(bO, 0.0); ArrayInitialize(bH, 0.0);
   ArrayInitialize(bL, 0.0); ArrayInitialize(bC, 0.0);
   ArrayInitialize(bClr, 0.0);

   ObjectsDeleteAll(0, PFX);
   g_id = 0;

   Calc(rates_total, time, open, high, low, close, live);
   if(InpHTF1) DrawHTF(InpHTF1TF, InpHTF1BullLine, InpHTF1BullFill, InpHTF1BearLine, InpHTF1BearFill, time[rates_total - 1]);
   if(InpHTF2) DrawHTF(InpHTF2TF, InpHTF2BullLine, InpHTF2BullFill, InpHTF2BearLine, InpHTF2BearFill, time[rates_total - 1]);

   ChartRedraw();
   return rates_total;
}

//+------------------------------------------------------------------+
bool BullFVG(int i, const double &o[], const double &h[], const double &l[], const double &c[])
{ return (l[i] - h[i - 2] > 0) && (o[i - 1] < c[i - 1]); }

bool BearFVG(int i, const double &o[], const double &h[], const double &l[], const double &c[])
{ return (l[i - 2] - h[i] > 0) && (o[i - 1] > c[i - 1]); }

void AddZone(Zone &z[], double top, double bot, int left, int created, bool bull, bool isOB, string txt)
{
   int n = ArraySize(z);
   ArrayResize(z, n + 1, 256);
   z[n].top = top; z[n].bot = bot; z[n].left = left; z[n].created = created;
   z[n].mitBar = -1; z[n].bull = bull; z[n].isOB = isOB; z[n].txt = txt;
}

void ColorBar(int k, bool bull, const double &o[], const double &h[], const double &l[], const double &c[])
{
   if(!InpColorOB) return;
   bO[k] = o[k]; bH[k] = h[k]; bL[k] = l[k]; bC[k] = c[k];
   bClr[k] = bull ? 0 : 1;
}

//+------------------------------------------------------------------+
void Calc(int total, const datetime &t[], const double &o[], const double &h[],
          const double &l[], const double &c[], bool live)
{
   int last  = total - 2;                       // last CLOSED bar
   int start = MathMax(5, total - InpMaxBars);
   Zone z[];
   string alertMsg = "";

   for(int i = start; i <= last; i++)
   {
      // ---- mitigation of zones created on earlier bars ----
      if(!InpSimple)
      {
         double mitBull = (InpMit == MIT_CLOSE) ? c[i - 1] : l[i];
         double mitBear = (InpMit == MIT_CLOSE) ? c[i - 1] : h[i];
         for(int k = 0; k < ArraySize(z); k++)
         {
            if(z[k].mitBar >= 0 || z[k].created >= i) continue;
            if(z[k].bull  && mitBull < z[k].bot) z[k].mitBar = i;
            if(!z[k].bull && mitBear > z[k].top) z[k].mitBar = i;
         }
      }

      bool bf = BullFVG(i, o, h, l, c);
      bool sf = BearFVG(i, o, h, l, c);

      // ---- FVG ----
      if(InpShowFVG && bf) AddZone(z, l[i], h[i - 2], i - 2, i, true,  false, "");
      if(InpShowFVG && sf) AddZone(z, l[i - 2], h[i], i - 2, i, false, false, "");

      // ---- Bullish OB ----
      // Strategy rules: OB candle ANY colour with body < 50% of its range, FVG right after it (naked only)
      double rng2 = h[i-2] - l[i-2];
      bool   small2 = rng2 > 0 && MathAbs(o[i-2] - c[i-2]) < 0.5 * rng2;
      bool bNaked = InpStrategyRules ? (bf && c[i-1] > h[i-2] && small2)
                                     : (bf && o[i-2] > c[i-2] && c[i-1] > h[i-2]);
      bool bCov3  = !InpStrategyRules && bf && o[i-2] <= c[i-2] && o[i-3] > c[i-3] && c[i-1] > h[i-3] && !(o[i-2] > c[i-2]);
      bool bCov4  = !InpStrategyRules && bf && o[i-2] <= c[i-2] && o[i-3] <= c[i-3] && o[i-4] > c[i-4] && c[i-1] > h[i-4]
                    && !(o[i-2] > c[i-2] || o[i-3] > c[i-3]);
      bool bF5    = !((l[i-1] - h[i-3]) > 0 && o[i-3] > c[i-3]);
      bool bF6    = !((l[i-1] - h[i-3]) > 0 && o[i-3] > c[i-3]) && !((l[i-2] - h[i-4]) > 0 && o[i-4] > c[i-4])
                    && !((l[i-1] - h[i-3]) > 0 && o[i-4] > c[i-4]);

      // ---- Bearish OB ----
      bool sNaked = InpStrategyRules ? (sf && c[i-1] < l[i-2] && small2)
                                     : (sf && o[i-2] < c[i-2] && c[i-1] < l[i-2]);
      bool sCov3  = !InpStrategyRules && sf && o[i-2] >= c[i-2] && o[i-3] < c[i-3] && c[i-1] < l[i-3] && !(o[i-2] < c[i-2]);
      bool sCov4  = !InpStrategyRules && sf && o[i-2] >= c[i-2] && o[i-3] >= c[i-3] && o[i-4] < c[i-4] && c[i-1] < l[i-4]
                    && !(o[i-2] < c[i-2] || o[i-3] < c[i-3]);
      bool sF5    = !((l[i-3] - h[i-1]) > 0 && o[i-3] < c[i-3]);
      bool sF6    = !((l[i-3] - h[i-1]) > 0 && o[i-3] < c[i-3]) && !((l[i-4] - h[i-2]) > 0 && o[i-4] < c[i-4])
                    && !((l[i-3] - h[i-1]) > 0 && o[i-4] < c[i-4]);

      bool bullOB = false, bearOB = false;
      if(bNaked)        { ColorBar(i-2, true, o, h, l, c); bullOB = true; if(InpShowOB) AddZone(z, h[i-2], l[i-2], i-2, i, true, true, "Naked OB"); }
      if(bCov3 && bF5)  { ColorBar(i-3, true, o, h, l, c); bullOB = true; if(InpShowOB) AddZone(z, h[i-3], l[i-3], i-3, i, true, true, "Covered OB"); }
      if(bCov4 && bF6)  { ColorBar(i-4, true, o, h, l, c); bullOB = true; if(InpShowOB) AddZone(z, h[i-4], l[i-4], i-4, i, true, true, "Covered OB"); }
      if(sNaked)        { ColorBar(i-2, false, o, h, l, c); bearOB = true; if(InpShowOB) AddZone(z, h[i-2], l[i-2], i-2, i, false, true, "Naked OB"); }
      if(sCov3 && sF5)  { ColorBar(i-3, false, o, h, l, c); bearOB = true; if(InpShowOB) AddZone(z, h[i-3], l[i-3], i-3, i, false, true, "Covered OB"); }
      if(sCov4 && sF6)  { ColorBar(i-4, false, o, h, l, c); bearOB = true; if(InpShowOB) AddZone(z, h[i-4], l[i-4], i-4, i, false, true, "Covered OB"); }

      if(live && i == last)
      {
         if(InpAlertOB && bullOB)  alertMsg += "Bullish OB ";
         if(InpAlertOB && bearOB)  alertMsg += "Bearish OB ";
         if(InpAlertFVG && bf)     alertMsg += "Bullish FVG ";
         if(InpAlertFVG && sf)     alertMsg += "Bearish FVG ";
      }
   }

   // ---- draw ----
   datetime tRight = t[total - 1] + (datetime)PeriodSeconds() * InpExtendBars;
   for(int k = 0; k < ArraySize(z); k++)
   {
      datetime right;
      if(InpSimple)               right = t[z[k].created];
      else if(z[k].mitBar >= 0)
      {
         if(z[k].isOB ? InpDelOB : InpDelFVG) continue;
         right = t[z[k].mitBar];
      }
      else                        right = tRight;

      color line, fill;
      if(z[k].isOB) { line = z[k].bull ? InpBullOBLine  : InpBearOBLine;  fill = z[k].bull ? InpBullOBFill  : InpBearOBFill; }
      else          { line = z[k].bull ? InpBullFVGLine : InpBearFVGLine; fill = z[k].bull ? InpBullFVGFill : InpBearFVGFill; }
      Box(t[z[k].left], z[k].top, right, z[k].bot, fill, line, z[k].txt, false, z[k].isOB ? InpFillOB : InpFill);
   }

   if(alertMsg != "")
   {
      string m = _Symbol + " " + EnumToString((ENUM_TIMEFRAMES)Period()) + ": " + alertMsg;
      Alert(m);
      if(InpPush) SendNotification(m);
   }
}

//+------------------------------------------------------------------+
void DrawHTF(ENUM_TIMEFRAMES tf, color bullLine, color bullFill, color bearLine, color bearFill, datetime lastTime)
{
   if(PeriodSeconds(tf) <= PeriodSeconds()) return;
   MqlRates r[];
   ArraySetAsSeries(r, false);
   int n = CopyRates(_Symbol, tf, 0, InpHTFBars, r);
   if(n < 5) return;
   int last = n - 2;                                  // last closed HTF bar
   string tfName = StringSubstr(EnumToString(tf), 7); // "H1", "H4"...
   datetime tRight = lastTime + (datetime)PeriodSeconds() * InpExtendBars;

   for(int k = 2; k <= last; k++)
   {
      bool bull = (r[k].low - r[k-2].high > 0) && (r[k-1].open < r[k-1].close);
      bool bear = (r[k-2].low - r[k].high > 0) && (r[k-1].open > r[k-1].close);
      if(!bull && !bear) continue;
      double top = bull ? r[k].low    : r[k-2].low;
      double bot = bull ? r[k-2].high : r[k].high;

      int mit = -1;
      for(int j = k + 1; j <= last && mit < 0; j++)
      {
         double mb = (InpMit == MIT_CLOSE) ? r[j].close : r[j].low;
         double ms = (InpMit == MIT_CLOSE) ? r[j].close : r[j].high;
         if(bull && mb < bot) mit = j;
         if(bear && ms > top) mit = j;
      }
      if(mit >= 0 && InpDelFVG) continue;
      if(mit >= 0) continue;          // HTF: show only unmitigated gaps to keep chart clean
      Box(r[k-2].time, top, tRight, bot, bull ? bullFill : bearFill, bull ? bullLine : bearLine, tfName, true, InpFill);
   }
}

//+------------------------------------------------------------------+
void Box(datetime t1, double p1, datetime t2, double p2, color fill, color border, string txt, bool txtRight, bool doFill)
{
   if(doFill)
   {
      string n = PFX + "F" + IntegerToString(g_id++);
      ObjectCreate(0, n, OBJ_RECTANGLE, 0, t1, p1, t2, p2);
      ObjectSetInteger(0, n, OBJPROP_COLOR, fill);
      ObjectSetInteger(0, n, OBJPROP_FILL, true);
      ObjectSetInteger(0, n, OBJPROP_BACK, true);
      ObjectSetInteger(0, n, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, n, OBJPROP_HIDDEN, true);
   }

   string b = PFX + "L" + IntegerToString(g_id++);
   ObjectCreate(0, b, OBJ_RECTANGLE, 0, t1, p1, t2, p2);
   ObjectSetInteger(0, b, OBJPROP_COLOR, border);
   ObjectSetInteger(0, b, OBJPROP_FILL, false);
   ObjectSetInteger(0, b, OBJPROP_BACK, true);
   ObjectSetInteger(0, b, OBJPROP_WIDTH, 1);
   ObjectSetInteger(0, b, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, b, OBJPROP_HIDDEN, true);

   if(txt != "")
   {
      string tn = PFX + "T" + IntegerToString(g_id++);
      double top = MathMax(p1, p2);
      ObjectCreate(0, tn, OBJ_TEXT, 0, txtRight ? t2 : t1, top);
      ObjectSetString(0, tn, OBJPROP_TEXT, txt);
      ObjectSetString(0, tn, OBJPROP_FONT, "Arial");
      ObjectSetInteger(0, tn, OBJPROP_FONTSIZE, 7);
      ObjectSetInteger(0, tn, OBJPROP_COLOR, InpTextColor);
      ObjectSetInteger(0, tn, OBJPROP_ANCHOR, txtRight ? ANCHOR_RIGHT_UPPER : ANCHOR_LEFT_UPPER);
      ObjectSetInteger(0, tn, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, tn, OBJPROP_HIDDEN, true);
   }
}
//+------------------------------------------------------------------+
