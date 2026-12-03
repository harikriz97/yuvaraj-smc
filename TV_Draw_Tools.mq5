//+------------------------------------------------------------------+
//|                                               TV_Draw_Tools.mq5  |
//|  TradingView-style tools for MT5                                 |
//|  Left toolbar:                                                   |
//|   —  Horizontal line (1 click)     │  Vertical line (1 click)     |
//|   ▭  OB box (2 clicks)             ╱  Trend line (2 clicks)       |
//|   🗑  Delete selected               ✕  Delete all my drawings      |
//|  Single click on any line/box selects it -> drag to move,         |
//|  Delete key or 🗑 to delete. Esc = cancel tool / unselect.        |
//|  Navigation (TradingView-like):                                  |
//|   Mouse wheel = zoom in/out (keeps the right edge in place)       |
//|   Ctrl/Shift + wheel = normal MT5 scroll                          |
//|   Bottom-right: − + zoom, ↕ free move (drag up/down too), ⟲ reset |
//+------------------------------------------------------------------+
#property copyright "Yuvaraj SMC"
#property version   "2.00"
#property description "TradingView-style drawing toolbar + wheel zoom + easy select/move/delete"
#property indicator_chart_window
#property indicator_buffers 0
#property indicator_plots   0

input color InpLineColor = C'41,98,255';     // Line colour (TradingView blue)
input color InpBoxFill   = C'200,216,255';   // Box colour (light)
input int   InpX         = 70;               // Toolbar distance from the right edge
input int   InpY         = 44;               // Toolbar distance from the top
input bool  InpWheelZoom = true;             // Mouse wheel zooms (TradingView style)

#define BP "TVDBTN_"     // toolbar / nav buttons
#define DP "TVD_"        // drawings made by the toolbar
#define NT 7
#define GV_MAG "TVD_magnet"

string g_tools[NT] = {"hline", "vline", "box", "trend", "mag", "del", "clear"};
string g_icons[NT] = {"—", "│", "▭", "╱", "🧲", "🗑", "✕"};
string g_tips[NT]  = {"Horizontal line (1 click)", "Vertical line (1 click)", "OB box: click the OB candle (high-low, extended right)", "Trend line (2 clicks)",
                      "Magnet: snap to candle open/high/low/close", "Delete selected line / box", "Delete ALL drawings made with this toolbar"};
string g_hints[NT] = {"Click on chart: horizontal line", "Click on chart: vertical line", "Click the OB candle",
                      "Click 1st point of the line", "", "", ""};

bool Magnet() { return GlobalVariableCheck(GV_MAG) && GlobalVariableGet(GV_MAG) > 0; }

void MagState()
{
   bool on = Magnet();
   ObjectSetInteger(0, BP + "mag", OBJPROP_STATE, on);
   ObjectSetInteger(0, BP + "mag", OBJPROP_BGCOLOR, on ? C'255,224,178' : clrWhite);
}

// snap time to the bar and price to that bar's nearest open/high/low/close
double Snap(datetime &t, double p)
{
   int sh = iBarShift(_Symbol, _Period, t, false);
   if(sh < 0) return p;
   t = iTime(_Symbol, _Period, sh);
   double v[4]; v[0] = iOpen(_Symbol, _Period, sh); v[1] = iHigh(_Symbol, _Period, sh);
   v[2] = iLow(_Symbol, _Period, sh);  v[3] = iClose(_Symbol, _Period, sh);
   double best = p, d = DBL_MAX;
   for(int i = 0; i < 4; i++) if(v[i] > 0 && MathAbs(v[i] - p) < d) { d = MathAbs(v[i] - p); best = v[i]; }
   return best;
}

string g_nav[4]     = {"zout", "zin", "free", "reset"};
string g_navIcon[4] = {"−", "+", "↕", "⟲"};
string g_navTip[4]  = {"Zoom out", "Zoom in", "Free move: drag chart up/down too", "Reset: auto scale + latest candle"};

int      g_active = -1;
bool     g_havePt = false;
datetime g_t1;  double g_p1;
uint     g_ignoreUntil = 0;
bool     g_atEnd = true;  int g_rightBar = 0;  int g_restoreLeft = 0;

//+------------------------------------------------------------------+
void Btn(string n, string text, string tip, int corner, int x, int y, int w, int h)
{
   if(ObjectFind(0, n) < 0) ObjectCreate(0, n, OBJ_BUTTON, 0, 0, 0);
   ObjectSetInteger(0, n, OBJPROP_CORNER, corner);
   ObjectSetInteger(0, n, OBJPROP_XDISTANCE, x);
   ObjectSetInteger(0, n, OBJPROP_YDISTANCE, y);
   ObjectSetInteger(0, n, OBJPROP_XSIZE, w);
   ObjectSetInteger(0, n, OBJPROP_YSIZE, h);
   ObjectSetString(0, n, OBJPROP_TEXT, text);
   ObjectSetString(0, n, OBJPROP_FONT, "Segoe UI Symbol");
   ObjectSetInteger(0, n, OBJPROP_FONTSIZE, 11);
   ObjectSetInteger(0, n, OBJPROP_COLOR, C'40,44,56');
   ObjectSetInteger(0, n, OBJPROP_BGCOLOR, clrWhite);
   ObjectSetInteger(0, n, OBJPROP_BORDER_COLOR, C'200,204,214');
   ObjectSetInteger(0, n, OBJPROP_STATE, false);
   ObjectSetString(0, n, OBJPROP_TOOLTIP, tip);
   ObjectSetInteger(0, n, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, n, OBJPROP_HIDDEN, true);
   ObjectSetInteger(0, n, OBJPROP_ZORDER, 10);
}

int OnInit()
{
   // horizontal toolbar, top-right (fits small / tiled charts)
   for(int i = 0; i < NT; i++)
      Btn(BP + g_tools[i], g_icons[i], g_tips[i], CORNER_RIGHT_UPPER, InpX + (NT - i) * 32, InpY, 30, 24);
   ObjectSetInteger(0, BP + "del", OBJPROP_COLOR, C'220,50,50');
   ObjectSetString(0, BP + "mag", OBJPROP_FONT, "Segoe UI Emoji");
   ObjectSetString(0, BP + "del", OBJPROP_FONT, "Segoe UI Emoji");
   for(int i = 0; i < 4; i++)
      Btn(BP + g_nav[i], g_navIcon[i], g_navTip[i], CORNER_RIGHT_LOWER, 70 + (3 - i) * 30, 40, 28, 24);
   ChartSetInteger(0, CHART_EVENT_MOUSE_WHEEL, true);
   FreeState();
   SetActive(-1);
   MagState();
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   EventKillTimer();
   ObjectsDeleteAll(0, BP);          // remove toolbar only - drawings stay
   ChartRedraw();
}

int OnCalculate(const int rates_total, const int prev_calculated, const int begin, const double &price[])
{ return rates_total; }

//+------------------------------------------------------------------+
void Hint(string txt)
{
   string n = BP + "hint";
   if(txt == "") { ObjectDelete(0, n); return; }
   if(ObjectFind(0, n) < 0) ObjectCreate(0, n, OBJ_LABEL, 0, 0, 0);
   ObjectSetInteger(0, n, OBJPROP_CORNER, CORNER_RIGHT_UPPER);
   ObjectSetInteger(0, n, OBJPROP_ANCHOR, ANCHOR_RIGHT_UPPER);
   ObjectSetInteger(0, n, OBJPROP_XDISTANCE, InpX + 2);
   ObjectSetInteger(0, n, OBJPROP_YDISTANCE, InpY + 28);
   ObjectSetString(0, n, OBJPROP_TEXT, txt + "   (Esc = cancel)");
   ObjectSetString(0, n, OBJPROP_FONT, "Arial");
   ObjectSetInteger(0, n, OBJPROP_FONTSIZE, 9);
   ObjectSetInteger(0, n, OBJPROP_COLOR, InpLineColor);
   ObjectSetInteger(0, n, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, n, OBJPROP_HIDDEN, true);
}

void SetActive(int i)
{
   g_active = i; g_havePt = false;
   for(int j = 0; j < NT; j++)
   {
      ObjectSetInteger(0, BP + g_tools[j], OBJPROP_STATE, j == i);
      ObjectSetInteger(0, BP + g_tools[j], OBJPROP_BGCOLOR, j == i ? InpBoxFill : clrWhite);
   }
   Hint(i >= 0 ? g_hints[i] : "");
   MagState();
   ChartRedraw();
}

string NewName(string tool)
{
   static int seq = 0;
   return DP + tool + "_" + IntegerToString((long)TimeLocal()) + "_" + IntegerToString(seq++);
}

void Style(string n, color c, int width, bool back)
{
   ObjectSetInteger(0, n, OBJPROP_COLOR, c);
   ObjectSetInteger(0, n, OBJPROP_WIDTH, width);
   ObjectSetInteger(0, n, OBJPROP_STYLE, STYLE_SOLID);
   ObjectSetInteger(0, n, OBJPROP_BACK, back);
   ObjectSetInteger(0, n, OBJPROP_SELECTABLE, true);
   ObjectSetInteger(0, n, OBJPROP_SELECTED, false);
   ObjectSetInteger(0, n, OBJPROP_HIDDEN, false);     // visible in Objects List (Ctrl+B)
}

bool InToolbar(int x, int y)
{
   double s = TerminalInfoInteger(TERMINAL_SCREEN_DPI) / 96.0;
   if(s < 1.0) s = 1.0;
   int w = (int)ChartGetInteger(0, CHART_WIDTH_IN_PIXELS);
   return y <= (InpY + 26) * s && x >= w - (InpX + NT * 32 + 34) * s;
}

void UnselectAll()
{
   for(int i = ObjectsTotal(0) - 1; i >= 0; i--)
   {
      string n = ObjectName(0, i);
      if(StringFind(n, BP) != 0 && ObjectGetInteger(0, n, OBJPROP_SELECTED)) ObjectSetInteger(0, n, OBJPROP_SELECTED, false);
   }
}

int DeleteSelected()
{
   int cnt = 0;
   for(int i = ObjectsTotal(0) - 1; i >= 0; i--)
   {
      string n = ObjectName(0, i);
      if(StringFind(n, BP) == 0) continue;
      if(ObjectGetInteger(0, n, OBJPROP_SELECTED))
      { ObjectDelete(0, n); ObjectDelete(0, n + "_border"); cnt++; }
   }
   return cnt;
}

//+------------------------------------------------------------------+
// Navigation
void FreeState()
{
   bool on = (bool)ChartGetInteger(0, CHART_SCALEFIX);
   ObjectSetInteger(0, BP + "free", OBJPROP_STATE, on);
   ObjectSetInteger(0, BP + "free", OBJPROP_BGCOLOR, on ? InpBoxFill : clrWhite);
}

void RememberView()
{
   int first = (int)ChartGetInteger(0, CHART_FIRST_VISIBLE_BAR);
   int width = (int)ChartGetInteger(0, CHART_WIDTH_IN_BARS);
   g_rightBar = MathMax(0, first - width + 1);
   g_atEnd = (g_rightBar <= 1);
}

void RestoreView()
{
   if(g_atEnd) ChartNavigate(0, CHART_END, 0);
   else        ChartNavigate(0, CHART_END, -g_rightBar);
   ChartRedraw();
}

void Zoom(int dir)
{
   RememberView();
   int sc = (int)ChartGetInteger(0, CHART_SCALE) + dir;
   sc = MathMax(0, MathMin(5, sc));
   ChartSetInteger(0, CHART_SCALE, sc);
   RestoreView();
   g_restoreLeft = 3;                     // re-apply shortly (undo MT5's own wheel scroll)
   EventSetMillisecondTimer(40);
}

void OnTimer()
{
   if(g_restoreLeft > 0) { RestoreView(); g_restoreLeft--; }
   if(g_restoreLeft <= 0) EventKillTimer();
}

//+------------------------------------------------------------------+
void OnChartEvent(const int id, const long &lparam, const double &dparam, const string &sparam)
{
   // ---- buttons ----
   if(id == CHARTEVENT_OBJECT_CLICK && StringFind(sparam, BP) == 0)
   {
      g_ignoreUntil = GetTickCount() + 250;
      for(int i = 0; i < NT; i++)
         if(sparam == BP + g_tools[i])
         {
            if(g_tools[i] == "mag")      { GlobalVariableSet(GV_MAG, Magnet() ? 0 : 1); SetActive(g_active); MagState(); }
            else if(g_tools[i] == "clear") { ObjectsDeleteAll(0, DP); SetActive(-1); }
            else if(g_tools[i] == "del") { DeleteSelected(); SetActive(-1); }
            else SetActive(g_active == i ? -1 : i);
         }
      if(sparam == BP + "zin")   { Zoom(+1); ObjectSetInteger(0, sparam, OBJPROP_STATE, false); }
      if(sparam == BP + "zout")  { Zoom(-1); ObjectSetInteger(0, sparam, OBJPROP_STATE, false); }
      if(sparam == BP + "free")  { ChartSetInteger(0, CHART_SCALEFIX, !(bool)ChartGetInteger(0, CHART_SCALEFIX)); FreeState(); }
      if(sparam == BP + "reset")
      {
         ChartSetInteger(0, CHART_SCALEFIX, false); FreeState();
         ChartNavigate(0, CHART_END, 0);
         ObjectSetInteger(0, sparam, OBJPROP_STATE, false);
      }
      ChartRedraw();
      return;
   }

   // ---- single click on a line / box selects it (drag to move, Delete / 🗑 to delete) ----
   if(id == CHARTEVENT_OBJECT_CLICK && g_active < 0)
   {
      if(ObjectGetInteger(0, sparam, OBJPROP_SELECTABLE) && !ObjectGetInteger(0, sparam, OBJPROP_SELECTED))
      {
         ObjectSetInteger(0, sparam, OBJPROP_SELECTED, true);
         ChartRedraw();
      }
      return;
   }

   // ---- magnet while moving a box / trend line ----
   if(id == CHARTEVENT_OBJECT_DRAG && Magnet())
   {
      long type = ObjectGetInteger(0, sparam, OBJPROP_TYPE);
      if(type == OBJ_TREND)
      {
         for(int k = 0; k < 2; k++)
         {
            datetime t = (datetime)ObjectGetInteger(0, sparam, OBJPROP_TIME, k);
            double   p = ObjectGetDouble(0, sparam, OBJPROP_PRICE, k);
            p = Snap(t, p);
            ObjectSetInteger(0, sparam, OBJPROP_TIME, k, t);
            ObjectSetDouble(0, sparam, OBJPROP_PRICE, k, p);
         }
         ChartRedraw();
      }
      return;
   }

   // ---- keyboard ----
   if(id == CHARTEVENT_KEYDOWN)
   {
      if(lparam == 27) { SetActive(-1); UnselectAll(); ChartRedraw(); }     // Esc
      if(lparam == 46) { DeleteSelected(); ChartRedraw(); }                 // Delete
      return;
   }

   // ---- mouse wheel zoom ----
   if(id == CHARTEVENT_MOUSE_WHEEL && InpWheelZoom)
   {
      int flags = (int)(lparam >> 32);
      if((flags & 0x0008) != 0 || (flags & 0x0004) != 0) return;       // Ctrl / Shift: MT5 default
      Zoom(dparam > 0 ? +1 : -1);
      return;
   }

   // ---- drawing clicks ----
   if(id == CHARTEVENT_CLICK && g_active >= 0)
   {
      int x = (int)lparam, y = (int)dparam;
      if(GetTickCount() < g_ignoreUntil || InToolbar(x, y)) return;

      int sub; datetime t; double p;
      if(!ChartXYToTimePrice(0, x, y, sub, t, p) || sub != 0) return;
      string tool = g_tools[g_active];
      if(Magnet() && tool != "hline") p = Snap(t, p);

      if(tool == "hline")
      {
         if(Magnet())                                     // snap to the clicked candle's HIGH or LOW (nearest)
         {
            int sh = iBarShift(_Symbol, _Period, t, false);
            if(sh >= 0)
            {
               double hi = iHigh(_Symbol, _Period, sh), lo = iLow(_Symbol, _Period, sh);
               p = (MathAbs(p - hi) <= MathAbs(p - lo)) ? hi : lo;
            }
         }
         string n = NewName("H");
         ObjectCreate(0, n, OBJ_HLINE, 0, 0, p);
         Style(n, InpLineColor, 1, false);
         SetActive(-1);
      }
      else if(tool == "vline")
      {
         string n = NewName("V");
         ObjectCreate(0, n, OBJ_VLINE, 0, t, 0);
         Style(n, InpLineColor, 1, false);
         SetActive(-1);
      }
      else if(tool == "box")                               // OB box = clicked candle's high-low, extended right
      {
         int sh = iBarShift(_Symbol, _Period, t, false);
         if(sh >= 0)
         {
            datetime bt = iTime(_Symbol, _Period, sh);
            double   hi = iHigh(_Symbol, _Period, sh), lo = iLow(_Symbol, _Period, sh);
            datetime far = bt + (datetime)PeriodSeconds() * 5000;   // far to the right
            string n = NewName("OB");
            ObjectCreate(0, n, OBJ_RECTANGLE, 0, bt, hi, far, lo);
            Style(n, InpBoxFill, 1, true);
            ObjectSetInteger(0, n, OBJPROP_FILL, true);
            ObjectSetString(0, n, OBJPROP_TOOLTIP, "OB " + DoubleToString(lo, _Digits) + " - " + DoubleToString(hi, _Digits));
         }
         SetActive(-1);
      }
      else if(!g_havePt)                                   // trend line: first point
      {
         g_t1 = t; g_p1 = p; g_havePt = true;
         Hint("Click 2nd point of the line");
      }
      else
      {
         string n = NewName("TL");
         ObjectCreate(0, n, OBJ_TREND, 0, g_t1, g_p1, t, p);
         Style(n, InpLineColor, 2, false);
         ObjectSetInteger(0, n, OBJPROP_RAY_RIGHT, false);
         SetActive(-1);
      }
      ChartRedraw();
   }
}
//+------------------------------------------------------------------+
