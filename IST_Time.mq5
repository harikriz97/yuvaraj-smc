//+------------------------------------------------------------------+
//|                                                   IST_Time.mq5   |
//|  Shows chart time in IST (UTC+5:30) instead of broker time:      |
//|   - IST time scale along the bottom of the chart                 |
//|   - IST time box under the mouse (like TradingView crosshair)    |
//|   - IST clock in the top-right corner                            |
//|  Broker offset is detected automatically.                        |
//+------------------------------------------------------------------+
#property copyright "Yuvaraj SMC"
#property version   "1.00"
#property description "IST time scale, hover time and clock"
#property indicator_chart_window
#property indicator_buffers 0
#property indicator_plots   0

input int   InpLabels       = 10;               // Number of time labels
input bool  InpHideServer   = true;             // Hide broker (server) time scale
input color InpTextColor    = C'80,85,100';     // Time scale text
input color InpBoxBg        = C'19,23,34';      // Hover box background
input color InpBoxText      = clrWhite;         // Hover box text
input int   InpFontSize     = 8;                // Font size

#define PFX "IST_"
string g_mon[12] = {"Jan","Feb","Mar","Apr","May","Jun","Jul","Aug","Sep","Oct","Nov","Dec"};
datetime g_lastBar = 0;

//+------------------------------------------------------------------+
long ISTOffset()   // seconds to add to server time to get IST
{
   long off = (long)(TimeTradeServer() - TimeGMT());
   off = (long)MathRound(off / 1800.0) * 1800;
   return 19800 - off;
}

string Fmt(datetime t, bool withDate, bool withTime)
{
   MqlDateTime s;
   TimeToStruct(t, s);
   string d = IntegerToString(s.day) + " " + g_mon[s.mon - 1];
   string h = StringFormat("%02d:%02d", s.hour, s.min);
   if(withDate && withTime) return d + " " + h;
   return withDate ? d : h;
}

//+------------------------------------------------------------------+
int OnInit()
{
   ChartSetInteger(0, CHART_EVENT_MOUSE_MOVE, true);
   if(InpHideServer) ChartSetInteger(0, CHART_SHOW_DATE_SCALE, false);
   EventSetTimer(1);
   DrawScale();
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   EventKillTimer();
   ObjectsDeleteAll(0, PFX);
   if(InpHideServer) ChartSetInteger(0, CHART_SHOW_DATE_SCALE, true);
   ChartRedraw();
}

int OnCalculate(const int rates_total, const int prev_calculated, const int begin, const double &price[])
{
   datetime t = iTime(_Symbol, _Period, 0);
   if(t != g_lastBar) { g_lastBar = t; DrawScale(); }
   return rates_total;
}

void OnTimer()
{
   // IST clock (top-right)
   string n = PFX + "clock";
   if(ObjectFind(0, n) < 0)
   {
      ObjectCreate(0, n, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, n, OBJPROP_CORNER, CORNER_RIGHT_UPPER);
      ObjectSetInteger(0, n, OBJPROP_ANCHOR, ANCHOR_RIGHT_UPPER);
      ObjectSetInteger(0, n, OBJPROP_XDISTANCE, 70);
      ObjectSetInteger(0, n, OBJPROP_YDISTANCE, 24);     // below the EA name label
      ObjectSetString(0, n, OBJPROP_FONT, "Arial");
      ObjectSetInteger(0, n, OBJPROP_FONTSIZE, InpFontSize + 1);
      ObjectSetInteger(0, n, OBJPROP_COLOR, InpTextColor);
      ObjectSetInteger(0, n, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, n, OBJPROP_HIDDEN, true);
   }
   datetime ist = (datetime)(TimeGMT() + 19800);
   ObjectSetString(0, n, OBJPROP_TEXT, "IST " + TimeToString(ist, TIME_SECONDS));
   DrawScale();   // keeps scale in sync (also covers chart not ready at start)
}

//+------------------------------------------------------------------+
void DrawScale()
{
   ObjectsDeleteAll(0, PFX + "ax");
   int first   = (int)ChartGetInteger(0, CHART_FIRST_VISIBLE_BAR);
   int visible = (int)ChartGetInteger(0, CHART_VISIBLE_BARS);
   int height  = (int)ChartGetInteger(0, CHART_HEIGHT_IN_PIXELS);
   if(visible <= 0 || height <= 0) return;

   long off  = ISTOffset();
   int  step = MathMax(1, visible / MathMax(1, InpLabels));
   bool intraday = PeriodSeconds() < 86400;
   int  prevDay = -1;

   for(int s = first; s >= MathMax(0, first - visible + 1); s -= step)
   {
      datetime t = iTime(_Symbol, _Period, s);
      if(t == 0) continue;

      datetime ist = (datetime)(t + off);
      MqlDateTime d; TimeToStruct(ist, d);
      bool newDay = (d.day_of_year != prevDay);
      prevDay = d.day_of_year;
      string txt = intraday ? (newDay ? Fmt(ist, true, true) : Fmt(ist, false, true)) : Fmt(ist, true, false);

      string n = PFX + "ax" + IntegerToString(s);
      // anchored to the bar's own time -> always sits exactly under that candle
      ObjectCreate(0, n, OBJ_TEXT, 0, t, ChartGetDouble(0, CHART_PRICE_MIN));
      ObjectSetInteger(0, n, OBJPROP_ANCHOR, ANCHOR_LOWER);
      ObjectSetString(0, n, OBJPROP_TEXT, txt);
      ObjectSetString(0, n, OBJPROP_FONT, "Arial");
      ObjectSetInteger(0, n, OBJPROP_FONTSIZE, InpFontSize);
      ObjectSetInteger(0, n, OBJPROP_COLOR, InpTextColor);
      ObjectSetInteger(0, n, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, n, OBJPROP_HIDDEN, true);
   }
   ChartRedraw();
}

void DrawHover(int x, int y)
{
   int sub; datetime t; double p;
   string n = PFX + "hover";
   if(!ChartXYToTimePrice(0, x, y, sub, t, p) || t == 0) { ObjectDelete(0, n); return; }

   // snap to the bar under the mouse
   int shift = iBarShift(_Symbol, _Period, t, false);
   datetime bt = (shift >= 0) ? iTime(_Symbol, _Period, shift) : t;
   string txt = " " + Fmt((datetime)(bt + ISTOffset()), true, true) + " IST ";

   int height = (int)ChartGetInteger(0, CHART_HEIGHT_IN_PIXELS);
   int w = 118, h = 18;
   if(ObjectFind(0, n) < 0)
   {
      ObjectCreate(0, n, OBJ_EDIT, 0, 0, 0);
      ObjectSetInteger(0, n, OBJPROP_READONLY, true);
      ObjectSetInteger(0, n, OBJPROP_ALIGN, ALIGN_CENTER);
      ObjectSetInteger(0, n, OBJPROP_XSIZE, w);
      ObjectSetInteger(0, n, OBJPROP_YSIZE, h);
      ObjectSetInteger(0, n, OBJPROP_BGCOLOR, InpBoxBg);
      ObjectSetInteger(0, n, OBJPROP_BORDER_COLOR, InpBoxBg);
      ObjectSetInteger(0, n, OBJPROP_COLOR, InpBoxText);
      ObjectSetString(0, n, OBJPROP_FONT, "Arial");
      ObjectSetInteger(0, n, OBJPROP_FONTSIZE, InpFontSize);
      ObjectSetInteger(0, n, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, n, OBJPROP_HIDDEN, true);
      ObjectSetInteger(0, n, OBJPROP_ZORDER, 100);
   }
   ObjectSetInteger(0, n, OBJPROP_XDISTANCE, MathMax(0, x - w / 2));
   ObjectSetInteger(0, n, OBJPROP_YDISTANCE, height - h - 18);
   ObjectSetString(0, n, OBJPROP_TEXT, txt);
   ChartRedraw();
}

void OnChartEvent(const int id, const long &lparam, const double &dparam, const string &sparam)
{
   if(id == CHARTEVENT_CHART_CHANGE) DrawScale();
   if(id == CHARTEVENT_MOUSE_MOVE)   DrawHover((int)lparam, (int)dparam);
}
//+------------------------------------------------------------------+
