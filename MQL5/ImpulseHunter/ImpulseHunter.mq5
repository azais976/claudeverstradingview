//+------------------------------------------------------------------+
//|                                                ImpulseHunter.mq5 |
//|   EA XAUUSD M5 — détection d'impulsions violentes à la clôture   |
//|   Machine à états : SCAN -> IMPULSE_DETECTED -> WAIT_PULLBACK    |
//|                     -> IN_TRADE -> MANAGE -> FLAT                |
//|   Détection uniquement sur bougies clôturées (zéro repaint).     |
//|   Seule la gestion de position tourne à chaque tick.             |
//+------------------------------------------------------------------+
#property copyright   "ImpulseHunter"
#property link        ""
#property version     "1.00"
#property description "Détecte les impulsions violentes à la clôture des bougies M5 sur XAUUSD"
#property description "et trade la continuation (AGGRESSIVE) ou le retracement (SNIPER)."

#include <Trade\Trade.mqh>

//+------------------------------------------------------------------+
//| Énumérations                                                     |
//+------------------------------------------------------------------+
// Mode d'entrée
enum ENUM_ENTRY_MODE
  {
   AGGRESSIVE = 0,   // AGGRESSIVE : market à l'ouverture de la bougie suivante
   SNIPER     = 1    // SNIPER : ordre limite sur retracement
  };

// Référence du prix limite en mode SNIPER
enum ENUM_SNIPER_REF
  {
   SNIPER_RETRACE  = 0,  // % de retracement du range de l'impulsion
   SNIPER_FVG_EDGE = 1   // Bord du FVG détecté
  };

// États de la machine
enum ENUM_BOT_STATE
  {
   ST_SCAN = 0,          // Recherche d'impulsion
   ST_IMPULSE_DETECTED,  // Impulsion validée (transitoire)
   ST_WAIT_PULLBACK,     // Ordre limite en attente (mode sniper)
   ST_IN_TRADE,          // Position ouverte, avant breakeven
   ST_MANAGE,            // Position ouverte, breakeven fait
   ST_FLAT               // Trading bloqué (garde-fous journaliers)
  };

// Biais M15
enum ENUM_BIAS
  {
   BIAS_NEUTRAL = 0,     // Neutre : pas de trade
   BIAS_BULL    = 1,     // Haussier
   BIAS_BEAR    = -1     // Baissier
  };

//+------------------------------------------------------------------+
//| Inputs                                                           |
//+------------------------------------------------------------------+
input group "═══ PARAMÈTRES OPTIMISABLES (les 6 seuls à optimiser) ═══"
input double ImpulseATRMult   = 1.5;   // Corps mini de l'impulsion (× ATR14 M5)
input int    MinScore         = 3;     // Score minimum du signal (sur 4)
input double RiskReward       = 1.8;   // Ratio TP/SL (RR fixe)
input double RetracePct       = 50.0;  // % de retracement pour l'ordre sniper
input double OverextATRMult   = 3.0;   // Veto sur-extension (|close-EMA50| × ATR)
input int    StagnationBars   = 12;    // Sortie temporelle si < +0.5R après N bougies

input group "═══ CONTEXTE / FILTRES (réglages fixes) ═══"
input int    ServerToLocalOffsetHours = 1;     // Heures à AJOUTER à l'heure serveur pour obtenir UTC+4
input int    MaxSpreadPoints          = 40;    // Spread maximum (points)
input int    MinATRPoints             = 100;   // ATR(14) M5 minimum (points) — évite les marchés morts
input bool   UseNewsFilter            = false; // Filtre news calendrier MQL5 (off = compatible testeur)
input bool   UseBiasFilter            = true;  // Exiger l'alignement avec le biais M15

input group "═══ ENTRÉES ═══"
input ENUM_ENTRY_MODE EntryMode        = SNIPER;         // Mode d'entrée
input ENUM_SNIPER_REF SniperReference  = SNIPER_RETRACE; // Référence du prix limite sniper
input int             PendingExpiryBars = 6;             // Expiration de l'ordre limite (bougies M5)

input group "═══ VETOS ═══"
input bool   UseLiquidityVeto    = false; // Veto liquidité évidente (highs/lows égaux devant le trade)
input int    LiquidityTolPoints  = 30;    // Tolérance d'égalité des highs/lows (points)

input group "═══ RISQUE ═══"
input double RiskPercent     = 0.5;      // Risque par trade (% de l'équité)
input int    SLBufferPoints  = 30;       // Buffer du SL au-delà de l'origine de l'impulsion (points)
input long   MagicNumber     = 20260713; // Magic number

input group "═══ GESTION DE POSITION ═══"
input int    BEBufferPoints       = 10;    // Buffer du breakeven (points)
input bool   UseStructureTrailing = false; // Trailing sur structure M5 (swing highs/lows)
input int    TrailBufferPoints    = 30;    // Buffer du trailing (points)

input group "═══ GARDE-FOUS ═══"
input int    MaxTradesPerDay     = 3;    // Trades maximum par jour
input double DailyMaxLossPercent = 2.0;  // Stop journalier (% de l'équité en début de journée)

//+------------------------------------------------------------------+
//| Structure du signal d'impulsion                                  |
//+------------------------------------------------------------------+
struct SImpulseSignal
  {
   int       dir;         // +1 achat, -1 vente
   int       score;       // Score sur 4
   bool      hasFVG;      // FVG présent
   double    fvgTop;      // Haut de la zone FVG
   double    fvgBottom;   // Bas de la zone FVG
   double    impHigh;     // High de la bougie d'impulsion (index 2)
   double    impLow;      // Low de la bougie d'impulsion (index 2)
   double    slPrice;     // SL calculé (origine de l'impulsion + buffer)
   datetime  detectedAt;  // Heure de détection
  };

//+------------------------------------------------------------------+
//| Variables globales                                               |
//+------------------------------------------------------------------+
CTrade    trade;

int       g_atrM5   = INVALID_HANDLE;  // ATR(14) M5
int       g_emaM5   = INVALID_HANDLE;  // EMA50 M5
int       g_emaM15  = INVALID_HANDLE;  // EMA50 M15 (biais, calculé sans graphique ouvert)

ENUM_BOT_STATE g_state        = ST_SCAN;
ENUM_BIAS      g_bias         = BIAS_NEUTRAL;
datetime       g_lastBarTime  = 0;      // Détection de nouvelle bougie via iTime
ulong          g_posTicket    = 0;      // Ticket de la position en cours
ulong          g_orderTicket  = 0;      // Ticket de l'ordre limite en attente
datetime       g_orderPlacedBar = 0;    // Heure d'ouverture de la bougie où l'ordre a été posé
double         g_entryR       = 0.0;    // Distance de risque initiale (1R) en prix
bool           g_beDone       = false;  // Breakeven déjà effectué
bool           g_reachedHalfR = false;  // Le trade a atteint +0.5R au moins une fois
int            g_lastScore    = 0;      // Score de la dernière impulsion évaluée
string         g_lastSkip     = "";     // Raison du dernier skip (pour Comment + journal)

long           g_currentDay      = -1;   // Jour serveur courant (epoch/86400)
int            g_tradesToday     = 0;    // Trades ouverts aujourd'hui
double         g_dailyPnL        = 0.0;  // P&L réalisé du jour (devise du compte)
double         g_dayStartEquity  = 0.0;  // Équité en début de journée
bool           g_dailyStopHit    = false; // Stop journalier atteint

const string   OBJ_PREFIX = "IH_";      // Préfixe des objets graphiques

//+------------------------------------------------------------------+
//| Initialisation                                                   |
//+------------------------------------------------------------------+
int OnInit()
  {
   // --- Validation basique des paramètres
   if(RiskReward<=0.0 || RiskPercent<=0.0 || ImpulseATRMult<=0.0)
     {
      Print("ImpulseHunter [ERREUR] Paramètres invalides (RiskReward/RiskPercent/ImpulseATRMult doivent être > 0)");
      return(INIT_PARAMETERS_INCORRECT);
     }
   if(RetracePct<0.0 || RetracePct>100.0)
     {
      Print("ImpulseHunter [ERREUR] RetracePct doit être entre 0 et 100");
      return(INIT_PARAMETERS_INCORRECT);
     }
   if(MinScore<1 || MinScore>4)
     {
      Print("ImpulseHunter [ERREUR] MinScore doit être entre 1 et 4");
      return(INIT_PARAMETERS_INCORRECT);
     }

   // --- Avertissements non bloquants
   if(_Period!=PERIOD_M5)
      Print("ImpulseHunter [ATTENTION] Le graphique n'est pas en M5 — la détection utilise les données M5 quoi qu'il arrive.");
   if(StringFind(_Symbol,"XAU")<0)
      Print("ImpulseHunter [ATTENTION] Symbole ",_Symbol," — l'EA est calibré pour XAUUSD.");

   // --- Handles d'indicateurs (le M15 est récupéré en arrière-plan, sans graphique ouvert)
   g_atrM5  = iATR(_Symbol,PERIOD_M5,14);
   g_emaM5  = iMA(_Symbol,PERIOD_M5,50,0,MODE_EMA,PRICE_CLOSE);
   g_emaM15 = iMA(_Symbol,PERIOD_M15,50,0,MODE_EMA,PRICE_CLOSE);
   if(g_atrM5==INVALID_HANDLE || g_emaM5==INVALID_HANDLE || g_emaM15==INVALID_HANDLE)
     {
      Print("ImpulseHunter [ERREUR] Impossible de créer les handles d'indicateurs");
      return(INIT_FAILED);
     }

   // --- Configuration CTrade
   trade.SetExpertMagicNumber((ulong)MagicNumber);
   trade.SetDeviationInPoints(20);
   trade.SetTypeFillingBySymbol(_Symbol);

   // --- Historique M15 suffisant ? (non bloquant : le biais restera NEUTRE tant que non)
   if(Bars(_Symbol,PERIOD_M15)<250)
      Print("ImpulseHunter [ATTENTION] Historique M15 insuffisant au démarrage (",
            Bars(_Symbol,PERIOD_M15)," bougies) — biais NEUTRE tant que <250 bougies.");

   // --- Reprise d'état après redémarrage : position ou ordre existant avec notre magic
   ulong tk=0;
   if(FindOurPosition(tk))
     {
      g_posTicket=tk;
      g_state=ST_IN_TRADE;
      double entry=PositionGetDouble(POSITION_PRICE_OPEN);
      double sl   =PositionGetDouble(POSITION_SL);
      double tp   =PositionGetDouble(POSITION_TP);
      long   type =PositionGetInteger(POSITION_TYPE);
      // Reconstruction de 1R : depuis le TP (fiable même si le SL a déjà bougé), sinon depuis le SL
      if(tp>0.0)
         g_entryR=MathAbs(tp-entry)/RiskReward;
      else if(sl>0.0)
         g_entryR=MathAbs(entry-sl);
      g_beDone=(sl>0.0 && ((type==POSITION_TYPE_BUY && sl>=entry) || (type==POSITION_TYPE_SELL && sl<=entry)));
      if(g_beDone)
         g_state=ST_MANAGE;
      Print("ImpulseHunter [INFO] Position existante reprise (ticket ",tk,", 1R estimé=",DoubleToString(g_entryR,_Digits),")");
     }
   else if(FindOurOrder(tk))
     {
      g_orderTicket=tk;
      g_orderPlacedBar=iTime(_Symbol,PERIOD_M5,0); // approximation : l'expiration repart d'ici
      double op =OrderGetDouble(ORDER_PRICE_OPEN);
      double osl=OrderGetDouble(ORDER_SL);
      if(osl>0.0)
         g_entryR=MathAbs(op-osl);
      g_state=ST_WAIT_PULLBACK;
      Print("ImpulseHunter [INFO] Ordre limite existant repris (ticket ",tk,")");
     }

   Print("ImpulseHunter [INFO] Initialisé — mode ",(EntryMode==AGGRESSIVE?"AGGRESSIVE":"SNIPER"),
         ", magic ",MagicNumber);
   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
//| Désinitialisation                                                |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   if(g_atrM5!=INVALID_HANDLE)  IndicatorRelease(g_atrM5);
   if(g_emaM5!=INVALID_HANDLE)  IndicatorRelease(g_emaM5);
   if(g_emaM15!=INVALID_HANDLE) IndicatorRelease(g_emaM15);
   ObjectsDeleteAll(0,OBJ_PREFIX);
   Comment("");
  }

//+------------------------------------------------------------------+
//| Tick principal                                                   |
//+------------------------------------------------------------------+
void OnTick()
  {
   bool newBar=IsNewBarM5();
   UpdateDailyCounters(newBar);

   ulong posTicket=0, ordTicket=0;
   bool hasPos=FindOurPosition(posTicket);
   bool hasOrd=FindOurOrder(ordTicket);

   if(hasPos)
     {
      // Garde-fou : jamais un ordre en attente ET une position en même temps
      if(hasOrd)
        {
         if(!trade.OrderDelete(ordTicket))
            Print("ImpulseHunter [ERREUR] Suppression ordre orphelin refusée, retcode=",trade.ResultRetcode(),
                  " (",trade.ResultRetcodeDescription(),")");
        }
      // Transition : l'ordre sniper vient d'être exécuté
      if(g_state==ST_WAIT_PULLBACK)
        {
         g_beDone=false;
         g_reachedHalfR=false;
         g_tradesToday++;
         g_orderTicket=0;
         Print("ImpulseHunter [INFO] Ordre sniper exécuté — position ouverte (ticket ",posTicket,")");
        }
      g_posTicket=posTicket;
      if(g_state!=ST_IN_TRADE && g_state!=ST_MANAGE)
         g_state=ST_IN_TRADE;
      ManagePosition();   // BE, trailing, sortie temporelle — à chaque tick
     }
   else if(hasOrd)
     {
      g_orderTicket=ordTicket;
      g_state=ST_WAIT_PULLBACK;
      // Stop journalier atteint pendant l'attente → on annule l'ordre
      if(g_dailyStopHit || g_tradesToday>=MaxTradesPerDay)
        {
         if(trade.OrderDelete(g_orderTicket))
           {
            Print("ImpulseHunter [INFO] Ordre limite annulé (garde-fou journalier actif)");
            g_orderTicket=0;
            g_state=ST_FLAT;
           }
         else
            Print("ImpulseHunter [ERREUR] Annulation de l'ordre refusée, retcode=",trade.ResultRetcode(),
                  " (",trade.ResultRetcodeDescription(),")");
        }
      else if(newBar)
         CheckPendingExpiry();
     }
   else
     {
      // Transition : la position vient de se fermer (TP/SL/sortie manuelle)
      if(g_state==ST_IN_TRADE || g_state==ST_MANAGE)
        {
         g_posTicket=0;
         g_entryR=0.0;
         g_beDone=false;
         g_reachedHalfR=false;
         g_dailyPnL=ComputeDailyPnL();
         g_tradesToday=CountTradesToday();
         g_state=ST_SCAN;
         Print("ImpulseHunter [INFO] Position clôturée — P&L du jour: ",DoubleToString(g_dailyPnL,2));
        }
      // Transition : l'ordre limite a disparu (supprimé/expiré côté serveur)
      if(g_state==ST_WAIT_PULLBACK)
        {
         g_orderTicket=0;
         g_state=ST_SCAN;
        }
      // Détection uniquement à la clôture d'une bougie M5 (zéro logique intrabar)
      if(newBar)
         TryDetectImpulse();
     }

   UpdateComment();
  }

//+------------------------------------------------------------------+
//| Détection de nouvelle bougie M5 via iTime                        |
//+------------------------------------------------------------------+
bool IsNewBarM5()
  {
   datetime t=iTime(_Symbol,PERIOD_M5,0);
   if(t==0)
      return(false);
   if(t!=g_lastBarTime)
     {
      g_lastBarTime=t;
      return(true);
     }
   return(false);
  }

//+------------------------------------------------------------------+
//| Compteurs journaliers : reset à minuit heure serveur             |
//+------------------------------------------------------------------+
void UpdateDailyCounters(bool newBar)
  {
   datetime now=TimeCurrent();
   long day=(long)(now/86400);
   if(day!=g_currentDay)
     {
      g_currentDay=day;
      g_dayStartEquity=AccountInfoDouble(ACCOUNT_EQUITY);
      g_dailyStopHit=false;
      g_tradesToday=CountTradesToday();
      g_dailyPnL=ComputeDailyPnL();
      if(g_state==ST_FLAT)
         g_state=ST_SCAN;
      Print("ImpulseHunter [INFO] Nouvelle journée serveur — compteurs remis à zéro, équité de référence: ",
            DoubleToString(g_dayStartEquity,2));
     }
   else if(newBar)
     {
      // Rafraîchissement périodique (robuste aux redémarrages / trades manuels)
      g_tradesToday=CountTradesToday();
      g_dailyPnL=ComputeDailyPnL();
     }

   // Stop journalier : perte réalisée du jour >= X% de l'équité de début de journée
   if(!g_dailyStopHit && g_dayStartEquity>0.0 && g_dailyPnL <= -(DailyMaxLossPercent/100.0)*g_dayStartEquity)
     {
      g_dailyStopHit=true;
      Print("ImpulseHunter [STOP] Perte journalière ",DoubleToString(g_dailyPnL,2),
            " >= ",DoubleToString(DailyMaxLossPercent,1),"% de l'équité — plus aucun trade aujourd'hui.");
     }
  }

//+------------------------------------------------------------------+
//| Début de journée heure serveur                                   |
//+------------------------------------------------------------------+
datetime StartOfDayServer()
  {
   MqlDateTime dt;
   TimeToStruct(TimeCurrent(),dt);
   dt.hour=0;
   dt.min=0;
   dt.sec=0;
   return(StructToTime(dt));
  }

//+------------------------------------------------------------------+
//| Nombre de trades ouverts aujourd'hui (deals d'entrée, magic)     |
//+------------------------------------------------------------------+
int CountTradesToday()
  {
   if(!HistorySelect(StartOfDayServer(),TimeCurrent()+60))
      return(g_tradesToday);
   int count=0;
   int total=HistoryDealsTotal();
   for(int i=0;i<total;i++)
     {
      ulong tk=HistoryDealGetTicket(i);
      if(tk==0)
         continue;
      if(HistoryDealGetInteger(tk,DEAL_MAGIC)!=MagicNumber)
         continue;
      if(HistoryDealGetString(tk,DEAL_SYMBOL)!=_Symbol)
         continue;
      if(HistoryDealGetInteger(tk,DEAL_ENTRY)==DEAL_ENTRY_IN)
         count++;
     }
   return(count);
  }

//+------------------------------------------------------------------+
//| P&L réalisé du jour (profit + commission + swap, magic)          |
//+------------------------------------------------------------------+
double ComputeDailyPnL()
  {
   if(!HistorySelect(StartOfDayServer(),TimeCurrent()+60))
      return(g_dailyPnL);
   double pnl=0.0;
   int total=HistoryDealsTotal();
   for(int i=0;i<total;i++)
     {
      ulong tk=HistoryDealGetTicket(i);
      if(tk==0)
         continue;
      if(HistoryDealGetInteger(tk,DEAL_MAGIC)!=MagicNumber)
         continue;
      if(HistoryDealGetString(tk,DEAL_SYMBOL)!=_Symbol)
         continue;
      long entry=HistoryDealGetInteger(tk,DEAL_ENTRY);
      if(entry==DEAL_ENTRY_OUT || entry==DEAL_ENTRY_INOUT || entry==DEAL_ENTRY_OUT_BY)
         pnl+=HistoryDealGetDouble(tk,DEAL_PROFIT)
             +HistoryDealGetDouble(tk,DEAL_COMMISSION)
             +HistoryDealGetDouble(tk,DEAL_SWAP);
     }
   return(pnl);
  }

//+------------------------------------------------------------------+
//| Kill zones : 11h00–15h00 et 17h00–20h00 en UTC+4 (La Réunion)    |
//+------------------------------------------------------------------+
bool IsInKillZone()
  {
   MqlDateTime dt;
   TimeToStruct(TimeCurrent(),dt);
   // Conversion heure serveur -> UTC+4 via l'offset paramétré
   int localHour=(dt.hour+ServerToLocalOffsetHours+48)%24;
   int lm=localHour*60+dt.min;
   return((lm>=11*60 && lm<15*60) || (lm>=17*60 && lm<20*60));
  }

//+------------------------------------------------------------------+
//| Filtre news : événement USD à fort impact dans ±30 minutes       |
//| (le calendrier est indisponible dans le testeur -> renvoie false)|
//+------------------------------------------------------------------+
bool IsHighImpactNewsNear()
  {
   MqlCalendarValue values[];
   datetime from=TimeCurrent()-30*60;
   datetime to  =TimeCurrent()+30*60;
   if(!CalendarValueHistory(values,from,to,NULL,"USD"))
      return(false); // calendrier indisponible : on ne bloque pas
   int n=ArraySize(values);
   for(int i=0;i<n;i++)
     {
      MqlCalendarEvent ev;
      if(CalendarEventById(values[i].event_id,ev) && ev.importance==CALENDAR_IMPORTANCE_HIGH)
         return(true);
     }
   return(false);
  }

//+------------------------------------------------------------------+
//| Lecture de l'ATR(14) M5 à un shift donné                         |
//+------------------------------------------------------------------+
double GetATR(int shift)
  {
   double buf[1];
   if(CopyBuffer(g_atrM5,0,shift,1,buf)!=1)
      return(0.0);
   return(buf[0]);
  }

//+------------------------------------------------------------------+
//| Deux derniers swings (fractale 2/2) sur un timeframe donné       |
//| isLow=true : swing lows ; false : swing highs                    |
//| recent = le plus récent, previous = le précédent                 |
//+------------------------------------------------------------------+
bool GetLastTwoSwings(ENUM_TIMEFRAMES tf,bool isLow,double &recent,double &previous)
  {
   int found=0;
   for(int i=3;i<200;i++)
     {
      double v0,vm1,vm2,vp1,vp2;
      if(isLow)
        {
         v0 =iLow(_Symbol,tf,i);
         vm1=iLow(_Symbol,tf,i-1); vm2=iLow(_Symbol,tf,i-2);
         vp1=iLow(_Symbol,tf,i+1); vp2=iLow(_Symbol,tf,i+2);
        }
      else
        {
         v0 =iHigh(_Symbol,tf,i);
         vm1=iHigh(_Symbol,tf,i-1); vm2=iHigh(_Symbol,tf,i-2);
         vp1=iHigh(_Symbol,tf,i+1); vp2=iHigh(_Symbol,tf,i+2);
        }
      if(v0==0.0 || vp2==0.0)
         return(false); // historique insuffisant
      bool isSwing = isLow ? (v0<vm1 && v0<vm2 && v0<vp1 && v0<vp2)
                           : (v0>vm1 && v0>vm2 && v0>vp1 && v0>vp2);
      if(isSwing)
        {
         if(found==0)
            recent=v0;
         else
           {
            previous=v0;
            return(true);
           }
         found++;
         i+=2; // saute les bougies qui appartiennent à ce swing
        }
     }
   return(false);
  }

//+------------------------------------------------------------------+
//| Biais M15 calculé en arrière-plan (CopyBuffer/iClose, pas de     |
//| graphique M15 nécessaire)                                        |
//| BULL : close > EMA50 M15 ET dernier swing low > swing low préc.  |
//| BEAR : inverse. Sinon NEUTRE.                                    |
//+------------------------------------------------------------------+
ENUM_BIAS GetBiasM15()
  {
   if(Bars(_Symbol,PERIOD_M15)<250)
      return(BIAS_NEUTRAL); // historique insuffisant

   double ema[1];
   if(CopyBuffer(g_emaM15,0,1,1,ema)!=1)
      return(BIAS_NEUTRAL);
   double close1=iClose(_Symbol,PERIOD_M15,1); // dernière bougie M15 clôturée
   if(close1<=0.0)
      return(BIAS_NEUTRAL);

   double lowRecent=0,lowPrev=0,highRecent=0,highPrev=0;
   bool haveLows =GetLastTwoSwings(PERIOD_M15,true,lowRecent,lowPrev);
   bool haveHighs=GetLastTwoSwings(PERIOD_M15,false,highRecent,highPrev);

   if(close1>ema[0] && haveLows && lowRecent>lowPrev)
      return(BIAS_BULL);
   if(close1<ema[0] && haveHighs && highRecent<highPrev)
      return(BIAS_BEAR);
   return(BIAS_NEUTRAL);
  }

//+------------------------------------------------------------------+
//| Journalisation d'un skip (une seule fois par raison)             |
//+------------------------------------------------------------------+
void SetSkip(string reason)
  {
   if(reason!=g_lastSkip)
      Print("ImpulseHunter [SKIP] ",reason);
   g_lastSkip=reason;
  }

//+------------------------------------------------------------------+
//| Détection d'impulsion — appelée à chaque clôture de bougie M5    |
//+------------------------------------------------------------------+
void TryDetectImpulse()
  {
   // --- Garde-fous journaliers en premier
   if(g_dailyStopHit)
     {
      g_state=ST_FLAT;
      SetSkip("stop journalier actif (perte du jour)");
      return;
     }
   if(g_tradesToday>=MaxTradesPerDay)
     {
      g_state=ST_FLAT;
      SetSkip(StringFormat("max trades/jour atteint (%d/%d)",g_tradesToday,MaxTradesPerDay));
      return;
     }
   g_state=ST_SCAN;

   // --- Environnement de trading
   if(!TerminalInfoInteger(TERMINAL_TRADE_ALLOWED) || !MQLInfoInteger(MQL_TRADE_ALLOWED))
     {
      SetSkip("trading algorithmique désactivé dans le terminal");
      return;
     }
   if(SymbolInfoInteger(_Symbol,SYMBOL_TRADE_MODE)!=SYMBOL_TRADE_MODE_FULL)
     {
      SetSkip("marché fermé ou trading restreint sur le symbole");
      return;
     }
   if(Bars(_Symbol,PERIOD_M5)<60)
     {
      SetSkip("historique M5 insuffisant (<60 bougies)");
      return;
     }

   // --- 1. Filtres de contexte
   if(!IsInKillZone())
     {
      SetSkip("hors kill zone (11h-15h / 17h-20h UTC+4)");
      return;
     }
   long spread=SymbolInfoInteger(_Symbol,SYMBOL_SPREAD);
   if(spread>MaxSpreadPoints)
     {
      SetSkip(StringFormat("spread trop élevé (%d > %d points)",(int)spread,MaxSpreadPoints));
      return;
     }
   double atrNow=GetATR(1);
   if(atrNow<=0.0)
     {
      SetSkip("ATR indisponible (indicateur pas encore prêt)");
      return;
     }
   if(atrNow < MinATRPoints*_Point)
     {
      SetSkip(StringFormat("ATR trop faible (%.1f < %d points) — marché mort",atrNow/_Point,MinATRPoints));
      return;
     }
   if(UseNewsFilter && IsHighImpactNewsNear())
     {
      SetSkip("news USD à fort impact dans ±30 min");
      return;
     }

   // --- 2. Biais M15
   g_bias=GetBiasM15();
   if(UseBiasFilter && g_bias==BIAS_NEUTRAL)
     {
      SetSkip("biais M15 neutre");
      return;
     }

   // --- 3. Détection d'impulsion sur la bougie index 2 (bougies 1 et 3 pour le FVG)
   SImpulseSignal sig;
   if(!EvaluateCandidate(sig))
      return; // pas de bougie candidate exploitable (doji, données manquantes) — pas de log
   g_lastScore=sig.score;
   if(sig.score<MinScore)
      return; // score insuffisant — cas normal, pas de spam dans le journal
   if(UseBiasFilter && ((sig.dir>0 && g_bias!=BIAS_BULL) || (sig.dir<0 && g_bias!=BIAS_BEAR)))
     {
      SetSkip(StringFormat("impulsion %s contre le biais M15 %s (score %d)",
              sig.dir>0?"BULL":"BEAR",g_bias==BIAS_BULL?"BULL":"BEAR",sig.score));
      return;
     }

   // --- 4. Vetos
   string vetoReason="";
   if(!PassVetoes(sig,vetoReason))
     {
      SetSkip(vetoReason);
      return;
     }

   // --- Signal validé
   g_state=ST_IMPULSE_DETECTED;
   Print(StringFormat("ImpulseHunter [SIGNAL] Impulsion %s validée — score %d/4, FVG=%s, SL=%s",
         sig.dir>0?"BULL":"BEAR",sig.score,sig.hasFVG?"oui":"non",DoubleToString(sig.slPrice,_Digits)));
   DrawImpulse(sig);

   // --- 5. Entrée
   PlaceEntry(sig);
  }

//+------------------------------------------------------------------+
//| Évaluation de la bougie candidate (index 2) — score sur 4        |
//| a) corps >= ImpulseATRMult × ATR(14)                             |
//| b) clôture dans les 20% extrêmes du range                        |
//| c) FVG : bull si low(1) > high(3) ; bear si high(1) < low(3)     |
//| d) BOS : bull si high(2) > max highs 3..22 ; bear inverse        |
//+------------------------------------------------------------------+
bool EvaluateCandidate(SImpulseSignal &sig)
  {
   double o2=iOpen(_Symbol,PERIOD_M5,2);
   double c2=iClose(_Symbol,PERIOD_M5,2);
   double h2=iHigh(_Symbol,PERIOD_M5,2);
   double l2=iLow(_Symbol,PERIOD_M5,2);
   if(o2<=0.0 || c2<=0.0 || h2<=0.0 || l2<=0.0)
      return(false);

   double body=MathAbs(c2-o2);
   double range=h2-l2;
   if(body<=0.0 || range<=0.0)
      return(false); // doji ou bougie plate : pas de direction

   int dir=(c2>o2) ? 1 : -1;
   double atr=GetATR(2); // ATR au moment de la bougie d'impulsion
   if(atr<=0.0)
      return(false);

   int score=0;

   // a) Corps de la bougie >= multiple d'ATR
   if(body>=ImpulseATRMult*atr)
      score++;

   // b) Clôture dans les 20% extrêmes du range (peu de mèche dans le sens du mouvement)
   if(dir>0 && c2>=h2-0.20*range)
      score++;
   if(dir<0 && c2<=l2+0.20*range)
      score++;

   // c) FVG complet vérifié avec les bougies 1 et 3
   double l1=iLow(_Symbol,PERIOD_M5,1);
   double h1=iHigh(_Symbol,PERIOD_M5,1);
   double l3=iLow(_Symbol,PERIOD_M5,3);
   double h3=iHigh(_Symbol,PERIOD_M5,3);
   bool fvg=false;
   double fvgTop=0.0,fvgBottom=0.0;
   if(dir>0 && l1>h3)
     {
      fvg=true;
      fvgBottom=h3;   // zone FVG haussière : [high(3) ; low(1)]
      fvgTop=l1;
     }
   if(dir<0 && h1<l3)
     {
      fvg=true;
      fvgBottom=h1;   // zone FVG baissière : [high(1) ; low(3)]
      fvgTop=l3;
     }
   if(fvg)
      score++;

   // d) BOS : cassure du plus haut/bas des bougies 3 à 22
   bool bos=false;
   if(dir>0)
     {
      double mx=-DBL_MAX;
      for(int i=3;i<=22;i++)
         mx=MathMax(mx,iHigh(_Symbol,PERIOD_M5,i));
      bos=(h2>mx);
     }
   else
     {
      double mn=DBL_MAX;
      for(int i=3;i<=22;i++)
         mn=MathMin(mn,iLow(_Symbol,PERIOD_M5,i));
      bos=(l2<mn);
     }
   if(bos)
      score++;

   sig.dir=dir;
   sig.score=score;
   sig.hasFVG=fvg;
   sig.fvgTop=fvgTop;
   sig.fvgBottom=fvgBottom;
   sig.impHigh=h2;
   sig.impLow=l2;
   sig.detectedAt=iTime(_Symbol,PERIOD_M5,0);
   // SL à l'origine de l'impulsion + buffer
   sig.slPrice=(dir>0) ? l2-SLBufferPoints*_Point : h2+SLBufferPoints*_Point;
   return(true);
  }

//+------------------------------------------------------------------+
//| Vetos : sur-extension et liquidité évidente                      |
//+------------------------------------------------------------------+
bool PassVetoes(const SImpulseSignal &sig,string &reason)
  {
   // Veto sur-extension : le mouvement est déjà épuisé
   double ema[1];
   if(CopyBuffer(g_emaM5,0,1,1,ema)==1)
     {
      double c1=iClose(_Symbol,PERIOD_M5,1);
      double atr=GetATR(1);
      if(c1>0.0 && atr>0.0 && MathAbs(c1-ema[0])>OverextATRMult*atr)
        {
         reason=StringFormat("veto sur-extension: |close-EMA50|=%.2f > %.1f×ATR(%.2f)",
                             MathAbs(c1-ema[0]),OverextATRMult,atr);
         return(false);
        }
     }

   // Veto liquidité évidente (optionnel)
   if(UseLiquidityVeto && HasObviousLiquidity(sig))
     {
      reason="veto liquidité: highs/lows quasi égaux juste devant le sens du trade";
      return(false);
     }
   return(true);
  }

//+------------------------------------------------------------------+
//| Liquidité évidente : deux highs (ou lows) quasi égaux dans les   |
//| 30 dernières bougies, situés juste devant le sens du trade       |
//+------------------------------------------------------------------+
bool HasObviousLiquidity(const SImpulseSignal &sig)
  {
   double tol=LiquidityTolPoints*_Point;
   double atr=GetATR(1);
   if(atr<=0.0)
      return(false);
   double ref=iClose(_Symbol,PERIOD_M5,1);
   if(ref<=0.0)
      return(false);

   for(int i=1;i<=30;i++)
     {
      for(int j=i+2;j<=30;j++) // au moins 2 bougies d'écart entre les deux extrêmes
        {
         if(sig.dir>0)
           {
            double a=iHigh(_Symbol,PERIOD_M5,i);
            double b=iHigh(_Symbol,PERIOD_M5,j);
            if(a<=0.0 || b<=0.0)
               continue;
            if(MathAbs(a-b)<=tol)
              {
               double lvl=MathMax(a,b);
               // "juste devant" : au-dessus du prix, à moins de 1.5×ATR
               if(lvl>ref && lvl-ref<1.5*atr)
                  return(true);
              }
           }
         else
           {
            double a=iLow(_Symbol,PERIOD_M5,i);
            double b=iLow(_Symbol,PERIOD_M5,j);
            if(a<=0.0 || b<=0.0)
               continue;
            if(MathAbs(a-b)<=tol)
              {
               double lvl=MathMin(a,b);
               if(lvl<ref && ref-lvl<1.5*atr)
                  return(true);
              }
           }
        }
     }
   return(false);
  }

//+------------------------------------------------------------------+
//| Calcul du lot par % de risque de l'équité                        |
//| Normalisation VOLUME_MIN/MAX/STEP + valeur réelle du tick        |
//+------------------------------------------------------------------+
double CalcLot(double slDistPrice,int dir,double price)
  {
   double tickValue=SymbolInfoDouble(_Symbol,SYMBOL_TRADE_TICK_VALUE);
   double tickSize =SymbolInfoDouble(_Symbol,SYMBOL_TRADE_TICK_SIZE);
   if(tickValue<=0.0 || tickSize<=0.0 || slDistPrice<=0.0)
     {
      Print("ImpulseHunter [ERREUR] Valeurs de tick invalides pour le calcul du lot");
      return(0.0);
     }

   double riskMoney =AccountInfoDouble(ACCOUNT_EQUITY)*RiskPercent/100.0;
   double lossPerLot=slDistPrice/tickSize*tickValue; // perte pour 1 lot si le SL est touché
   if(lossPerLot<=0.0)
      return(0.0);
   double lot=riskMoney/lossPerLot;

   double minLot=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_MIN);
   double maxLot=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_MAX);
   double step  =SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_STEP);
   if(step<=0.0)
      step=0.01;

   lot=MathFloor(lot/step)*step;
   if(lot<minLot)
     {
      Print("ImpulseHunter [ATTENTION] Lot calculé < volume min — utilisation du volume min (risque réel > ",
            DoubleToString(RiskPercent,2),"%)");
      lot=minLot;
     }
   if(lot>maxLot)
      lot=maxLot;

   // Normalisation aux décimales du step
   int stepDigits=0;
   double s=step;
   while(s<1.0 && stepDigits<8)
     {
      s*=10.0;
      stepDigits++;
     }
   lot=NormalizeDouble(lot,stepDigits);

   // Vérification de la marge disponible
   double margin=0.0;
   ENUM_ORDER_TYPE ot=(dir>0)?ORDER_TYPE_BUY:ORDER_TYPE_SELL;
   if(OrderCalcMargin(ot,_Symbol,lot,price,margin))
     {
      double freeMargin=AccountInfoDouble(ACCOUNT_MARGIN_FREE);
      if(margin>freeMargin)
        {
         // Réduction proportionnelle puis re-vérification
         double reduced=MathFloor(lot*(freeMargin/margin)*0.95/step)*step;
         if(reduced<minLot)
           {
            Print("ImpulseHunter [ERREUR] Marge libre insuffisante même pour le volume min — trade annulé");
            return(0.0);
           }
         lot=NormalizeDouble(reduced,stepDigits);
         Print("ImpulseHunter [ATTENTION] Lot réduit à ",DoubleToString(lot,stepDigits)," (marge insuffisante)");
        }
     }
   return(lot);
  }

//+------------------------------------------------------------------+
//| Retcode CTrade acceptable ?                                      |
//+------------------------------------------------------------------+
bool RetcodeOK()
  {
   uint rc=trade.ResultRetcode();
   return(rc==TRADE_RETCODE_DONE || rc==TRADE_RETCODE_PLACED || rc==TRADE_RETCODE_DONE_PARTIAL);
  }

//+------------------------------------------------------------------+
//| Ouverture d'une position market (mode AGGRESSIVE ou fallback)    |
//+------------------------------------------------------------------+
bool OpenMarket(int dir,double slPrice,string tag)
  {
   double ask=SymbolInfoDouble(_Symbol,SYMBOL_ASK);
   double bid=SymbolInfoDouble(_Symbol,SYMBOL_BID);
   double entry=(dir>0)?ask:bid;

   double slDist=MathAbs(entry-slPrice);
   long stopsLevel=SymbolInfoInteger(_Symbol,SYMBOL_TRADE_STOPS_LEVEL);
   if(slDist<stopsLevel*_Point)
     {
      SetSkip(StringFormat("SL trop proche du prix (%.1f < %d points de stops level)",slDist/_Point,(int)stopsLevel));
      return(false);
     }

   double tp=(dir>0) ? entry+RiskReward*slDist : entry-RiskReward*slDist;
   double lot=CalcLot(slDist,dir,entry);
   if(lot<=0.0)
     {
      SetSkip("lot invalide — trade annulé");
      return(false);
     }

   double slN=NormalizeDouble(slPrice,_Digits);
   double tpN=NormalizeDouble(tp,_Digits);

   bool sent=(dir>0) ? trade.Buy(lot,_Symbol,0.0,slN,tpN,tag)
                     : trade.Sell(lot,_Symbol,0.0,slN,tpN,tag);
   if(sent && RetcodeOK())
     {
      g_entryR=slDist;
      g_beDone=false;
      g_reachedHalfR=false;
      g_tradesToday++;
      g_state=ST_IN_TRADE;
      g_lastSkip="";
      PrintFormat("ImpulseHunter [TRADE] %s market %.2f lot @ %s | SL=%s TP=%s (1R=%.2f)",
                  dir>0?"BUY":"SELL",lot,DoubleToString(entry,_Digits),
                  DoubleToString(slN,_Digits),DoubleToString(tpN,_Digits),slDist);
      return(true);
     }
   PrintFormat("ImpulseHunter [ERREUR] Ordre market refusé — retcode=%d (%s)",
               trade.ResultRetcode(),trade.ResultRetcodeDescription());
   return(false);
  }

//+------------------------------------------------------------------+
//| Placement de l'entrée selon le mode                              |
//+------------------------------------------------------------------+
void PlaceEntry(SImpulseSignal &sig)
  {
   // AGGRESSIVE : market à l'ouverture de la bougie qui suit la confirmation
   if(EntryMode==AGGRESSIVE)
     {
      OpenMarket(sig.dir,sig.slPrice,"ImpulseHunter AGG");
      return;
     }

   // SNIPER : ordre limite sur retracement
   double entry;
   if(SniperReference==SNIPER_FVG_EDGE && sig.hasFVG)
     {
      // Bord du FVG le plus proche du prix : haut de zone pour un buy, bas pour un sell
      entry=(sig.dir>0) ? sig.fvgTop : sig.fvgBottom;
     }
   else
     {
      // % de retracement du range de l'impulsion
      double range=sig.impHigh-sig.impLow;
      entry=(sig.dir>0) ? sig.impHigh-(RetracePct/100.0)*range
                        : sig.impLow +(RetracePct/100.0)*range;
     }

   double slDist=MathAbs(entry-sig.slPrice);
   long stopsLevel=SymbolInfoInteger(_Symbol,SYMBOL_TRADE_STOPS_LEVEL);
   double minDist=stopsLevel*_Point;
   if(slDist<=0.0 || slDist<minDist)
     {
      SetSkip("distance SL invalide pour l'ordre limite");
      return;
     }

   double ask=SymbolInfoDouble(_Symbol,SYMBOL_ASK);
   double bid=SymbolInfoDouble(_Symbol,SYMBOL_BID);

   // Si le prix a déjà retracé jusqu'au niveau, un ordre limite serait invalide -> entrée market
   if((sig.dir>0 && ask-entry<minDist) || (sig.dir<0 && entry-bid<minDist))
     {
      Print("ImpulseHunter [INFO] Prix déjà au niveau sniper — entrée market directe");
      OpenMarket(sig.dir,sig.slPrice,"ImpulseHunter SNIPER-MKT");
      return;
     }

   double tp=(sig.dir>0) ? entry+RiskReward*slDist : entry-RiskReward*slDist;
   double lot=CalcLot(slDist,sig.dir,entry);
   if(lot<=0.0)
     {
      SetSkip("lot invalide — ordre limite annulé");
      return;
     }

   double entryN=NormalizeDouble(entry,_Digits);
   double slN   =NormalizeDouble(sig.slPrice,_Digits);
   double tpN   =NormalizeDouble(tp,_Digits);

   // Expiration gérée manuellement (compatible tous brokers) : voir CheckPendingExpiry()
   bool sent=(sig.dir>0)
             ? trade.BuyLimit(lot,entryN,_Symbol,slN,tpN,ORDER_TIME_GTC,0,"ImpulseHunter SNIPER")
             : trade.SellLimit(lot,entryN,_Symbol,slN,tpN,ORDER_TIME_GTC,0,"ImpulseHunter SNIPER");
   if(sent && RetcodeOK())
     {
      g_orderTicket=trade.ResultOrder();
      g_orderPlacedBar=iTime(_Symbol,PERIOD_M5,0);
      g_entryR=slDist;   // 1R connu dès le placement — réutilisé à l'exécution
      g_state=ST_WAIT_PULLBACK;
      g_lastSkip="";
      PrintFormat("ImpulseHunter [ORDRE] %s LIMIT %.2f lot @ %s | SL=%s TP=%s (expire dans %d bougies)",
                  sig.dir>0?"BUY":"SELL",lot,DoubleToString(entryN,_Digits),
                  DoubleToString(slN,_Digits),DoubleToString(tpN,_Digits),PendingExpiryBars);
     }
   else
      PrintFormat("ImpulseHunter [ERREUR] Ordre limite refusé — retcode=%d (%s)",
                  trade.ResultRetcode(),trade.ResultRetcodeDescription());
  }

//+------------------------------------------------------------------+
//| Expiration manuelle de l'ordre limite après N bougies M5         |
//+------------------------------------------------------------------+
void CheckPendingExpiry()
  {
   if(g_orderTicket==0)
      return;
   int barsSince=iBarShift(_Symbol,PERIOD_M5,g_orderPlacedBar);
   if(barsSince<PendingExpiryBars)
      return;
   if(trade.OrderDelete(g_orderTicket))
     {
      Print("ImpulseHunter [INFO] Ordre sniper expiré après ",PendingExpiryBars," bougies — supprimé");
      g_orderTicket=0;
      g_entryR=0.0;
      g_state=ST_SCAN;
     }
   else
      Print("ImpulseHunter [ERREUR] Suppression de l'ordre expiré refusée — retcode=",
            trade.ResultRetcode()," (",trade.ResultRetcodeDescription(),")");
  }

//+------------------------------------------------------------------+
//| Gestion de position à chaque tick : BE, stagnation, trailing     |
//+------------------------------------------------------------------+
void ManagePosition()
  {
   if(!PositionSelectByTicket(g_posTicket))
      return;

   long   type =PositionGetInteger(POSITION_TYPE);
   double entry=PositionGetDouble(POSITION_PRICE_OPEN);
   double sl   =PositionGetDouble(POSITION_SL);
   double tp   =PositionGetDouble(POSITION_TP);
   datetime opened=(datetime)PositionGetInteger(POSITION_TIME);

   double bid=SymbolInfoDouble(_Symbol,SYMBOL_BID);
   double ask=SymbolInfoDouble(_Symbol,SYMBOL_ASK);
   double profitDist=(type==POSITION_TYPE_BUY) ? bid-entry : entry-ask;

   // Reconstruction de 1R si perdu (redémarrage de l'EA)
   if(g_entryR<=0.0)
     {
      if(tp>0.0 && RiskReward>0.0)
         g_entryR=MathAbs(tp-entry)/RiskReward;
      else if(sl>0.0)
         g_entryR=MathAbs(entry-sl);
     }
   if(g_entryR<=0.0)
      return;

   // Suivi du seuil +0.5R (pour la sortie temporelle)
   if(profitDist>=0.5*g_entryR)
      g_reachedHalfR=true;

   // --- Breakeven à +1R (+ petit buffer)
   if(!g_beDone && profitDist>=g_entryR)
     {
      double newSL=(type==POSITION_TYPE_BUY) ? entry+BEBufferPoints*_Point
                                             : entry-BEBufferPoints*_Point;
      newSL=NormalizeDouble(newSL,_Digits);
      bool better=(type==POSITION_TYPE_BUY) ? (sl==0.0 || newSL>sl) : (sl==0.0 || newSL<sl);
      if(better)
        {
         if(trade.PositionModify(g_posTicket,newSL,tp))
           {
            g_beDone=true;
            g_state=ST_MANAGE;
            Print("ImpulseHunter [GESTION] Breakeven placé à ",DoubleToString(newSL,_Digits)," (+1R atteint)");
           }
         else
            Print("ImpulseHunter [ERREUR] Modification BE refusée — retcode=",
                  trade.ResultRetcode()," (",trade.ResultRetcodeDescription(),")");
        }
      else
         g_beDone=true; // le SL est déjà mieux placé (trailing/reprise) : rien à faire
     }

   // --- Sortie temporelle : l'impulsion qui ne suit pas est morte
   int barsSince=iBarShift(_Symbol,PERIOD_M5,opened);
   if(!g_reachedHalfR && barsSince>=StagnationBars)
     {
      if(trade.PositionClose(g_posTicket))
        {
         Print("ImpulseHunter [GESTION] Sortie temporelle après ",barsSince,
               " bougies sans atteindre +0.5R");
         return;
        }
      Print("ImpulseHunter [ERREUR] Clôture temporelle refusée — retcode=",
            trade.ResultRetcode()," (",trade.ResultRetcodeDescription(),")");
     }

   // --- Trailing sur structure (optionnel, seulement après le breakeven)
   if(UseStructureTrailing && g_beDone)
      TrailOnStructure(type,sl,tp,bid,ask);
  }

//+------------------------------------------------------------------+
//| Dernier swing M5 (fractale 2/2) pour le trailing                 |
//+------------------------------------------------------------------+
bool FindLastSwingM5(bool isLow,double &level)
  {
   for(int i=3;i<=60;i++)
     {
      double v0,vm1,vm2,vp1,vp2;
      if(isLow)
        {
         v0 =iLow(_Symbol,PERIOD_M5,i);
         vm1=iLow(_Symbol,PERIOD_M5,i-1); vm2=iLow(_Symbol,PERIOD_M5,i-2);
         vp1=iLow(_Symbol,PERIOD_M5,i+1); vp2=iLow(_Symbol,PERIOD_M5,i+2);
        }
      else
        {
         v0 =iHigh(_Symbol,PERIOD_M5,i);
         vm1=iHigh(_Symbol,PERIOD_M5,i-1); vm2=iHigh(_Symbol,PERIOD_M5,i-2);
         vp1=iHigh(_Symbol,PERIOD_M5,i+1); vp2=iHigh(_Symbol,PERIOD_M5,i+2);
        }
      if(v0==0.0 || vp2==0.0)
         return(false);
      bool isSwing = isLow ? (v0<vm1 && v0<vm2 && v0<vp1 && v0<vp2)
                           : (v0>vm1 && v0>vm2 && v0>vp1 && v0>vp2);
      if(isSwing)
        {
         level=v0;
         return(true);
        }
     }
   return(false);
  }

//+------------------------------------------------------------------+
//| Trailing du SL sur les swings M5                                 |
//+------------------------------------------------------------------+
void TrailOnStructure(long type,double sl,double tp,double bid,double ask)
  {
   long stopsLevel=SymbolInfoInteger(_Symbol,SYMBOL_TRADE_STOPS_LEVEL);
   double minDist=stopsLevel*_Point;
   double swing=0.0;

   if(type==POSITION_TYPE_BUY)
     {
      if(!FindLastSwingM5(true,swing))
         return;
      double newSL=NormalizeDouble(swing-TrailBufferPoints*_Point,_Digits);
      // On ne fait que monter le SL, jamais le baisser
      if(newSL>sl && newSL<bid-minDist)
        {
         if(!trade.PositionModify(g_posTicket,newSL,tp))
            Print("ImpulseHunter [ERREUR] Trailing refusé — retcode=",
                  trade.ResultRetcode()," (",trade.ResultRetcodeDescription(),")");
        }
     }
   else
     {
      if(!FindLastSwingM5(false,swing))
         return;
      double newSL=NormalizeDouble(swing+TrailBufferPoints*_Point,_Digits);
      if((sl==0.0 || newSL<sl) && newSL>ask+minDist)
        {
         if(!trade.PositionModify(g_posTicket,newSL,tp))
            Print("ImpulseHunter [ERREUR] Trailing refusé — retcode=",
                  trade.ResultRetcode()," (",trade.ResultRetcodeDescription(),")");
        }
     }
  }

//+------------------------------------------------------------------+
//| Recherche de notre position (une seule à la fois, par magic)     |
//| Laisse la position trouvée sélectionnée.                         |
//+------------------------------------------------------------------+
bool FindOurPosition(ulong &ticket)
  {
   for(int i=PositionsTotal()-1;i>=0;i--)
     {
      ulong tk=PositionGetTicket(i);
      if(tk==0)
         continue;
      if(PositionGetString(POSITION_SYMBOL)==_Symbol && PositionGetInteger(POSITION_MAGIC)==MagicNumber)
        {
         ticket=tk;
         return(true);
        }
     }
   return(false);
  }

//+------------------------------------------------------------------+
//| Recherche de notre ordre en attente (par magic)                  |
//| Laisse l'ordre trouvé sélectionné.                               |
//+------------------------------------------------------------------+
bool FindOurOrder(ulong &ticket)
  {
   for(int i=OrdersTotal()-1;i>=0;i--)
     {
      ulong tk=OrderGetTicket(i);
      if(tk==0)
         continue;
      if(OrderGetString(ORDER_SYMBOL)==_Symbol && OrderGetInteger(ORDER_MAGIC)==MagicNumber)
        {
         ticket=tk;
         return(true);
        }
     }
   return(false);
  }

//+------------------------------------------------------------------+
//| Affichage : flèche sur l'impulsion + rectangle sur le FVG        |
//+------------------------------------------------------------------+
void DrawImpulse(const SImpulseSignal &sig)
  {
   datetime t2=iTime(_Symbol,PERIOD_M5,2);
   double atr=GetATR(1);
   if(atr<=0.0)
      atr=10*_Point;

   // Flèche sur la bougie d'impulsion
   string arrowName=OBJ_PREFIX+"ARW_"+TimeToString(t2,TIME_DATE|TIME_MINUTES);
   if(sig.dir>0)
     {
      if(ObjectCreate(0,arrowName,OBJ_ARROW_UP,0,t2,sig.impLow-0.3*atr))
        {
         ObjectSetInteger(0,arrowName,OBJPROP_COLOR,clrLime);
         ObjectSetInteger(0,arrowName,OBJPROP_WIDTH,2);
        }
     }
   else
     {
      if(ObjectCreate(0,arrowName,OBJ_ARROW_DOWN,0,t2,sig.impHigh+0.3*atr))
        {
         ObjectSetInteger(0,arrowName,OBJPROP_COLOR,clrRed);
         ObjectSetInteger(0,arrowName,OBJPROP_WIDTH,2);
        }
     }

   // Rectangle sur la zone FVG
   if(sig.hasFVG)
     {
      string rectName=OBJ_PREFIX+"FVG_"+TimeToString(t2,TIME_DATE|TIME_MINUTES);
      datetime t3=iTime(_Symbol,PERIOD_M5,3);
      datetime t1=iTime(_Symbol,PERIOD_M5,1);
      if(ObjectCreate(0,rectName,OBJ_RECTANGLE,0,t3,sig.fvgBottom,t1+PeriodSeconds(PERIOD_M5),sig.fvgTop))
        {
         ObjectSetInteger(0,rectName,OBJPROP_COLOR,(sig.dir>0)?clrDodgerBlue:clrOrangeRed);
         ObjectSetInteger(0,rectName,OBJPROP_FILL,true);
         ObjectSetInteger(0,rectName,OBJPROP_BACK,true);
        }
     }
   ChartRedraw();
  }

//+------------------------------------------------------------------+
//| Comment() : état de la machine et statistiques du jour           |
//+------------------------------------------------------------------+
void UpdateComment()
  {
   string stateTxt;
   switch(g_state)
     {
      case ST_SCAN:             stateTxt="SCAN";             break;
      case ST_IMPULSE_DETECTED: stateTxt="IMPULSE_DETECTED"; break;
      case ST_WAIT_PULLBACK:    stateTxt="WAIT_PULLBACK";    break;
      case ST_IN_TRADE:         stateTxt="IN_TRADE";         break;
      case ST_MANAGE:           stateTxt="MANAGE";           break;
      default:                  stateTxt="FLAT";             break;
     }
   string biasTxt=(g_bias==BIAS_BULL)?"BULL":(g_bias==BIAS_BEAR)?"BEAR":"NEUTRE";
   string currency=AccountInfoString(ACCOUNT_CURRENCY);

   Comment(StringFormat(
      "═══ ImpulseHunter — %s M5 ═══\n"
      "État        : %s\n"
      "Biais M15   : %s\n"
      "Dernier score d'impulsion : %d/4 (min %d)\n"
      "Trades du jour : %d/%d\n"
      "P&L du jour    : %.2f %s\n"
      "Stop journalier: %s\n"
      "Dernier skip   : %s",
      _Symbol,stateTxt,biasTxt,g_lastScore,MinScore,
      g_tradesToday,MaxTradesPerDay,g_dailyPnL,currency,
      g_dailyStopHit?"ACTIF":"non",
      g_lastSkip==""?"—":g_lastSkip));
  }
//+------------------------------------------------------------------+
