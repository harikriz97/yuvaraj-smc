//+------------------------------------------------------------------+
//|                                        H4_Sweep_Telegram.mq5     |
//|  First H4 candle of the day -> high/low range.                   |
//|  Bearish sweep: price trades above H4 high, then an M1 candle    |
//|                 CLOSES back below the H4 high.                   |
//|  Bullish sweep: price trades below H4 low, then an M1 candle     |
//|                 CLOSES back above the H4 low.                    |
//|  Sends alert to Telegram (+ MT5 popup). Alert only, NO trades.   |
//+------------------------------------------------------------------+
#property copyright "Yuvaraj SMC"
#property version   "1.00"
#property description "First 4H candle high/low sweep + M1 close back inside -> Telegram alert (alert only, no trading)"

input group "Telegram"
input string InpBotToken      = "";      // Bot Token (from @BotFather)
input string InpChatId        = "";      // Chat ID
input bool   InpSendTestMsg   = true;    // Send test message when EA starts

input group "Settings"
input string InpSymbol        = "";      // Symbol (empty = chart symbol, e.g. XAUUSD)
input bool   InpOncePerDay    = true;    // Only one alert per side per day
input bool   InpPopupAlert    = true;    // Also show MT5 popup alert
input bool   InpPushAlert     = false;   // Also send MT5 mobile push notification
input bool   InpDrawLines     = true;    // Draw H4 high/low lines on chart
input color  InpHighColor     = clrTomato;
input color  InpLowColor      = clrDodgerBlue;

#define PFX "H4SW_"

string   g_sym;
datetime g_day        = 0;     // current server day start
bool     g_rangeReady = false;
double   g_h4High     = 0, g_h4Low = 0;
datetime g_h4Time     = 0;
bool     g_tradedAbove = false, g_tradedBelow = false;
bool     g_bearSent    = false, g_bullSent    = false;
datetime g_lastM1      = 0;

//+------------------------------------------------------------------+
int OnInit()
{
   g_sym = (InpSymbol == "") ? _Symbol : InpSymbol;
   if(!SymbolSelect(g_sym, true))
   {
      Print("Symbol not found: ", g_sym);
      return INIT_PARAMETERS_INCORRECT;
   }
   if(InpBotToken == "" || InpChatId == "")
      Print("WARNING: Telegram Bot Token / Chat ID empty - only MT5 alerts will work.");

   EventSetTimer(5);   // check every 5 sec (works even if chart TF is not M1)

   if(InpSendTestMsg && InpBotToken != "" && InpChatId != "")
      SendTelegram("✅ H4 Sweep Alert EA started on " + g_sym);

   CheckLogic();
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   EventKillTimer();
   ObjectsDeleteAll(0, PFX);
}

void OnTick()  { CheckLogic(); }
void OnTimer() { CheckLogic(); }

//+------------------------------------------------------------------+
void ResetDay(datetime day)
{
   g_day = day;
   g_rangeReady = false;
   g_tradedAbove = g_tradedBelow = false;
   g_bearSent = g_bullSent = false;
   g_h4High = g_h4Low = 0;
   g_h4Time = 0;
}

// Load first H4 candle of the day (only once it has fully closed)
bool LoadRange()
{
   MqlRates h4[];
   ArraySetAsSeries(h4, false);
   int n = CopyRates(g_sym, PERIOD_H4, g_day, g_day + 86400 - 1, h4);
   if(n < 2) return false;            // need first H4 closed => a 2nd H4 bar exists

   g_h4Time = h4[0].time;
   g_h4High = h4[0].high;
   g_h4Low  = h4[0].low;
   g_rangeReady = true;

   // Replay M1 bars after the H4 candle so a restart doesn't miss state
   MqlRates m1[];
   ArraySetAsSeries(m1, false);
   datetime from = g_h4Time + PeriodSeconds(PERIOD_H4);
   int k = CopyRates(g_sym, PERIOD_M1, from, TimeCurrent(), m1);
   for(int i = 0; i < k - 1; i++)     // only closed bars, no alerts for history
      ProcessBar(m1[i], false);

   if(InpDrawLines) DrawRange();
   Print(g_sym, " first H4 (", TimeToString(g_h4Time), ") High=",
         DoubleToString(g_h4High, _Digits), " Low=", DoubleToString(g_h4Low, _Digits));
   return true;
}

//+------------------------------------------------------------------+
void CheckLogic()
{
   datetime now = TimeCurrent();
   if(now == 0) return;
   datetime day = now - (now % 86400);
   if(day != g_day) ResetDay(day);

   if(!g_rangeReady && !LoadRange()) return;

   // last CLOSED M1 bar
   MqlRates m1[];
   ArraySetAsSeries(m1, true);
   if(CopyRates(g_sym, PERIOD_M1, 1, 1, m1) != 1) return;
   if(m1[0].time == g_lastM1) return;
   if(m1[0].time < g_h4Time + PeriodSeconds(PERIOD_H4)) return;
   g_lastM1 = m1[0].time;

   ProcessBar(m1[0], true);
}

// Sweep logic for one closed M1 bar
void ProcessBar(const MqlRates &b, bool live)
{
   if(b.time > g_lastM1) g_lastM1 = b.time;
   int dg = (int)SymbolInfoInteger(g_sym, SYMBOL_DIGITS);

   // ---- Bearish: took H4 high, closed back below ----
   if(b.high > g_h4High) g_tradedAbove = true;
   if(g_tradedAbove && b.close < g_h4High)
   {
      if(!(InpOncePerDay && g_bearSent))
      {
         if(live)
            Notify("🔴 BEARISH SWEEP - " + g_sym +
                   "\nFirst 4H High swept: " + DoubleToString(g_h4High, dg) +
                   "\n1M closed back below at: " + DoubleToString(b.close, dg) +
                   "\nSweep high: " + DoubleToString(MathMax(b.high, g_h4High), dg) +
                   "\nTime: " + ToIST(b.time + 60));
         g_bearSent = true;
      }
      g_tradedAbove = false;   // reset - needs a new sweep for next alert
   }

   // ---- Bullish: took H4 low, closed back above ----
   if(b.low < g_h4Low) g_tradedBelow = true;
   if(g_tradedBelow && b.close > g_h4Low)
   {
      if(!(InpOncePerDay && g_bullSent))
      {
         if(live)
            Notify("🟢 BULLISH SWEEP - " + g_sym +
                   "\nFirst 4H Low swept: " + DoubleToString(g_h4Low, dg) +
                   "\n1M closed back above at: " + DoubleToString(b.close, dg) +
                   "\nSweep low: " + DoubleToString(MathMin(b.low, g_h4Low), dg) +
                   "\nTime: " + ToIST(b.time + 60));
         g_bullSent = true;
      }
      g_tradedBelow = false;
   }
}

//+------------------------------------------------------------------+
// Server time -> IST (UTC+5:30). Server offset auto-detected, rounded to 30 min.
string ToIST(datetime serverTime)
{
   long off = (long)(TimeCurrent() - TimeGMT());
   off = (long)MathRound(off / 1800.0) * 1800;
   datetime ist = (datetime)(serverTime - off + 19800);
   return TimeToString(ist, TIME_DATE | TIME_MINUTES) + " IST";
}

void Notify(string msg)
{
   Print(msg);
   if(InpPopupAlert) Alert(msg);
   if(InpPushAlert)  SendNotification(msg);
   if(InpBotToken != "" && InpChatId != "") SendTelegram(msg);
}

string UrlEncode(string s)
{
   uchar bytes[];
   int n = StringToCharArray(s, bytes, 0, WHOLE_ARRAY, CP_UTF8) - 1; // drop null
   string out = "";
   for(int i = 0; i < n; i++)
   {
      uchar c = bytes[i];
      if((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
         c == '-' || c == '_' || c == '.' || c == '~')
         out += CharToString(c);
      else
         out += StringFormat("%%%02X", c);
   }
   return out;
}

bool SendTelegram(string text)
{
   string url  = "https://api.telegram.org/bot" + InpBotToken + "/sendMessage";
   string body = "chat_id=" + UrlEncode(InpChatId) + "&text=" + UrlEncode(text);
   char data[], result[];
   StringToCharArray(body, data, 0, StringLen(body));   // ASCII after encoding, no null
   string headers = "Content-Type: application/x-www-form-urlencoded\r\n";
   string resHeaders;

   ResetLastError();
   int code = WebRequest("POST", url, headers, 5000, data, result, resHeaders);
   if(code == -1)
   {
      int err = GetLastError();
      Print("Telegram WebRequest failed, error ", err,
            (err == 4014 ? " -> Add https://api.telegram.org in Tools > Options > Expert Advisors > Allow WebRequest" : ""));
      return false;
   }
   if(code != 200)
   {
      Print("Telegram HTTP ", code, ": ", CharArrayToString(result));
      return false;
   }
   return true;
}

//+------------------------------------------------------------------+
void DrawRange()
{
   ObjectsDeleteAll(0, PFX);
   datetime t1 = g_h4Time;
   datetime t2 = g_day + 86400;
   DrawLine(PFX + "HI", t1, t2, g_h4High, InpHighColor, "First 4H High");
   DrawLine(PFX + "LO", t1, t2, g_h4Low,  InpLowColor,  "First 4H Low");
   ChartRedraw();
}

void DrawLine(string name, datetime t1, datetime t2, double price, color c, string tip)
{
   ObjectCreate(0, name, OBJ_TREND, 0, t1, price, t2, price);
   ObjectSetInteger(0, name, OBJPROP_COLOR, c);
   ObjectSetInteger(0, name, OBJPROP_STYLE, STYLE_DASH);
   ObjectSetInteger(0, name, OBJPROP_WIDTH, 1);
   ObjectSetInteger(0, name, OBJPROP_RAY_RIGHT, false);
   ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
   ObjectSetString(0, name, OBJPROP_TOOLTIP, tip);
}
//+------------------------------------------------------------------+
