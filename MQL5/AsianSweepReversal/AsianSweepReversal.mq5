//+------------------------------------------------------------------+
//|                                           AsianSweepReversal.mq5 |
//|   EA XAUUSD M5 — faux breakout du range asiatique à l'ouverture  |
//|   de Londres (Judas swing) : construction du range, sweep d'un   |
//|   côté pendant la fenêtre de chasse, confirmation de rejet, puis |
//|   entrée dans le sens OPPOSÉ au sweep.                           |
//|                                                                  |
//|   Machine à états : BUILD_RANGE -> ARMED -> SWEEP_DETECTED       |
//|                     -> CONFIRMED -> IN_TRADE -> DONE             |
//|   Détection uniquement sur bougies M5 clôturées (zéro repaint).  |
//|   Seule la gestion de position tourne à chaque tick.             |
//+------------------------------------------------------------------+
#property copyright   "AsianSweepReversal"
#property link        ""
#property version     "1.00"
#property description "Fade du faux breakout du range asiatique sur XAUUSD M5 :"
#property description "sweep du range pendant la fenêtre de Londres, confirmation de rejet,"
#property description "entrée à contre-sens avec SL structurel. Un seul trade par jour."

#include <Trade\Trade.mqh>

//+------------------------------------------------------------------+
//| Énumérations                                                     |
//+------------------------------------------------------------------+
// Mode de confirmation du rejet après le sweep
enum ENUM_CONFIRM_MODE
  {
   CLOSE_BACK_INSIDE = 0,  // Clôture M5 de retour à l'intérieur du range
   CHOCH             = 1   // Micro change of character (cassure du dernier swing opposé)
  };

// États de la machine
enum ENUM_BOT_STATE
  {
   ST_BUILD_RANGE = 0,   // Construction du range asiatique
   ST_ARMED,             // Range figé et valide, attente du sweep
   ST_SWEEP_DETECTED,    // Sweep détecté, attente de confirmation
   ST_CONFIRMED,         // Rejet confirmé, entrée à l'ouverture de la bougie suivante
   ST_IN_TRADE,          // Position ouverte
   ST_DONE               // Journée terminée — plus aucun trade jusqu'au lendemain
  };

//+------------------------------------------------------------------+
//| Inputs                                                           |
//+------------------------------------------------------------------+
input group "═══ PARAMÈTRES OPTIMISABLES (les 4 seuls à optimiser) ═══"
input int    SweepBufferPoints  = 30;   // Dépassement mini du range pour valider le sweep (points)
input double RangeMinATRPct     = 0.3;  // Taille mini du range (× ATR14 Daily) — couple avec Max
input double RangeMaxATRPct     = 1.2;  // Taille maxi du range (× ATR14 Daily) — couple avec Min
input int    ConfirmTimeoutBars = 6;    // Bougies M5 max pour confirmer après le sweep
input double RiskReward         = 2.0;  // TP2 = RR × risque initial (plafonné au high/low de la veille)

input group "═══ GESTION DU TEMPS — heures en UTC+4, La Réunion (fixes) ═══"
input int    ServerToLocalOffsetHours = 1;   // Heures à AJOUTER à l'heure serveur pour obtenir UTC+4
input int    AsiaStartHour            = 4;   // Début de la session asiatique (heure locale)
input int    AsiaEndHour              = 11;  // Fin de la session asiatique = gel du range
input int    HuntStartHour            = 11;  // Début de la fenêtre de chasse au sweep
input int    HuntEndHour              = 14;  // Fin de la fenêtre de chasse
input int    ForceCloseHour           = 20;  // Clôture forcée de la position (heure locale)

input group "═══ CONFIRMATION ═══"
input ENUM_CONFIRM_MODE ConfirmMode = CLOSE_BACK_INSIDE; // Mode de confirmation du rejet

input group "═══ FILTRES / VETOS ═══"
input bool   UseH4BiasVeto   = true;  // Veto anti-tendance H4 (EMA50 + 3 bougies directionnelles)
input bool   UseNewsFilter   = false; // Skip la journée si news USD à fort impact dans la fenêtre (off = compatible testeur)
input int    MaxSpreadPoints = 40;    // Spread maximum à l'entrée (points)

input group "═══ RISQUE ═══"
input double RiskPercent    = 0.5;      // Risque par trade (% de l'équité)
input int    SLBufferPoints = 30;       // Buffer du SL au-delà de l'extrême du sweep (points)
input int    BEBufferPoints = 10;       // Buffer du breakeven après TP1 (points)
input long   MagicNumber    = 20260714; // Magic number (différent d'ImpulseHunter pour cohabiter)

input group "═══ GARDE-FOUS ═══"
input double DailyMaxLossPercent = 2.0; // Stop journalier (% de l'équité en début de journée)

// Seuil de distance du veto H4 en multiple d'ATR H4 — réglage fixe volontairement
// non exposé en input (anti-overfitting)
const double H4_BIAS_ATR_MULT = 1.0;

//+------------------------------------------------------------------+
//| Variables globales                                               |
//+------------------------------------------------------------------+
CTrade    trade;

int       g_atrD1 = INVALID_HANDLE;   // ATR(14) Daily — filtre qualité du range
int       g_emaH4 = INVALID_HANDLE;   // EMA50 H4 — veto anti-tendance
int       g_atrH4 = INVALID_HANDLE;   // ATR(14) H4 — seuil de distance du veto

ENUM_BOT_STATE g_state       = ST_BUILD_RANGE;
long           g_localDay    = -1;    // Jour local courant ((serveur+offset)/86400)
datetime       g_lastBarTime = 0;     // Détection de nouvelle bougie M5 via iTime

// Range asiatique
bool     g_haveRange    = false;
double   g_asiaHigh     = 0.0;
double   g_asiaLow      = 0.0;
double   g_rangeSizePts = 0.0;        // Taille du range en points (au gel)
double   g_rangeATRPct  = 0.0;        // Taille du range en % de l'ATR Daily (au gel)

// Sweep
int      g_sweepSide    = 0;          // +1 sweep du haut (on vendra), -1 sweep du bas (on achètera)
double   g_sweepExtreme = 0.0;        // Extrême de la mèche du sweep (base du SL structurel)
datetime g_sweepBarTime = 0;          // Heure d'ouverture de la bougie de sweep
datetime g_confirmBarTime = 0;        // Heure d'ouverture de la bougie de confirmation

// Position
ulong    g_posTicket   = 0;
double   g_tp1Price    = 0.0;         // Côté opposé du range (clôture partielle 50%)
bool     g_tp1Done     = false;
double   g_initialRisk = 0.0;         // Distance entrée-SL initiale (en prix)

// Journalier
double   g_dailyPnL       = 0.0;
double   g_dayStartEquity = 0.0;
string   g_doneReason     = "";       // Raison du passage en DONE (skip de la journée)
string   g_lastSkip       = "";       // Dernier message de skip (dédoublonnage des logs)

const string OBJ_PREFIX = "ASR_";     // Préfixe des objets graphiques

//+------------------------------------------------------------------+
//| Initialisation                                                   |
//+------------------------------------------------------------------+
int OnInit()
  {
   // --- Validation des paramètres
   if(RiskReward<=0.0 || RiskPercent<=0.0)
     {
      Print("AsianSweepReversal [ERREUR] RiskReward et RiskPercent doivent être > 0");
      return(INIT_PARAMETERS_INCORRECT);
     }
   if(RangeMinATRPct<=0.0 || RangeMaxATRPct<=RangeMinATRPct)
     {
      Print("AsianSweepReversal [ERREUR] Il faut 0 < RangeMinATRPct < RangeMaxATRPct");
      return(INIT_PARAMETERS_INCORRECT);
     }
   if(AsiaStartHour<0 || AsiaStartHour>23 || AsiaEndHour<0 || AsiaEndHour>23 ||
      HuntStartHour<0 || HuntStartHour>23 || HuntEndHour<0 || HuntEndHour>23 ||
      ForceCloseHour<0 || ForceCloseHour>23)
     {
      Print("AsianSweepReversal [ERREUR] Les heures doivent être entre 0 et 23");
      return(INIT_PARAMETERS_INCORRECT);
     }
   if(AsiaStartHour>=AsiaEndHour || HuntStartHour>=HuntEndHour)
     {
      Print("AsianSweepReversal [ERREUR] Fenêtres horaires incohérentes (début >= fin)");
      return(INIT_PARAMETERS_INCORRECT);
     }
   if(HuntStartHour<AsiaEndHour)
      Print("AsianSweepReversal [ATTENTION] La fenêtre de chasse commence avant la fin de la session asiatique");
   if(ForceCloseHour<=HuntEndHour)
      Print("AsianSweepReversal [ATTENTION] ForceCloseHour <= HuntEndHour — les trades seront coupés très tôt");

   // --- Avertissements non bloquants
   if(_Period!=PERIOD_M5)
      Print("AsianSweepReversal [ATTENTION] Le graphique n'est pas en M5 — la détection utilise les données M5 quoi qu'il arrive.");
   if(StringFind(_Symbol,"XAU")<0)
      Print("AsianSweepReversal [ATTENTION] Symbole ",_Symbol," — l'EA est calibré pour XAUUSD.");

   // --- Handles d'indicateurs (D1 et H4 récupérés en arrière-plan, sans graphique ouvert)
   g_atrD1=iATR(_Symbol,PERIOD_D1,14);
   g_emaH4=iMA(_Symbol,PERIOD_H4,50,0,MODE_EMA,PRICE_CLOSE);
   g_atrH4=iATR(_Symbol,PERIOD_H4,14);
   if(g_atrD1==INVALID_HANDLE || g_emaH4==INVALID_HANDLE || g_atrH4==INVALID_HANDLE)
     {
      Print("AsianSweepReversal [ERREUR] Impossible de créer les handles d'indicateurs D1/H4");
      return(INIT_FAILED);
     }
   if(Bars(_Symbol,PERIOD_D1)<20)
      Print("AsianSweepReversal [ATTENTION] Historique D1 insuffisant — le filtre qualité du range skippera les journées tant que l'ATR D1 est indisponible.");
   if(Bars(_Symbol,PERIOD_H4)<60)
      Print("AsianSweepReversal [ATTENTION] Historique H4 insuffisant — le veto H4 restera inactif tant que l'EMA50 H4 est indisponible.");

   // --- Configuration CTrade
   trade.SetExpertMagicNumber((ulong)MagicNumber);
   trade.SetDeviationInPoints(20);
   trade.SetTypeFillingBySymbol(_Symbol);

   // Le reset journalier + la reconstruction du jour (EA démarré en cours de
   // journée) se font au premier tick via CheckDailyReset()/RebuildToday().
   g_localDay=-1;

   Print("AsianSweepReversal [INFO] Initialisé — magic ",MagicNumber,
         ", confirmation ",(ConfirmMode==CLOSE_BACK_INSIDE?"CLOSE_BACK_INSIDE":"CHOCH"));
   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
//| Désinitialisation                                                |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   if(g_atrD1!=INVALID_HANDLE) IndicatorRelease(g_atrD1);
   if(g_emaH4!=INVALID_HANDLE) IndicatorRelease(g_emaH4);
   if(g_atrH4!=INVALID_HANDLE) IndicatorRelease(g_atrH4);
   ObjectsDeleteAll(0,OBJ_PREFIX);
   Comment("");
  }

//+------------------------------------------------------------------+
//| Tick principal                                                   |
//+------------------------------------------------------------------+
void OnTick()
  {
   CheckDailyReset();            // reset complet à minuit heure locale
   bool newBar=IsNewBarM5();

   ulong ticket=0;
   bool hasPos=FindOurPosition(ticket);

   if(hasPos)
     {
      g_posTicket=ticket;
      if(g_state!=ST_IN_TRADE)
         g_state=ST_IN_TRADE;
      ManagePosition();          // TP1 partiel, BE, clôture forcée — à chaque tick
     }
   else
     {
      // Transition : la position vient de se fermer → journée terminée (un seul trade/jour)
      if(g_state==ST_IN_TRADE)
        {
         g_posTicket=0;
         g_dailyPnL=ComputeDailyPnL();
         SetDone(StringFormat("trade du jour terminé — P&L du jour: %.2f",g_dailyPnL));
        }

      if(newBar && g_state!=ST_DONE)
        {
         g_dailyPnL=ComputeDailyPnL();
         // Stop journalier (utile surtout en cohabitation/redémarrage)
         if(g_state!=ST_DONE && g_dayStartEquity>0.0 &&
            g_dailyPnL<=-(DailyMaxLossPercent/100.0)*g_dayStartEquity)
            SetDone(StringFormat("stop journalier atteint (%.2f)",g_dailyPnL));

         if(g_state!=ST_DONE && g_state!=ST_CONFIRMED)
            ProcessClosedBar(1); // toute la détection, sur la bougie clôturée
        }

      // Entrée : à l'ouverture de la bougie qui suit la confirmation
      // (retentée à chaque tick tant que la fenêtre d'entrée est valide, ex. spread)
      if(g_state==ST_CONFIRMED)
         TryEnter();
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
//| Helpers temps : conversion serveur -> UTC+4                      |
//+------------------------------------------------------------------+
// Heure locale (UTC+4) correspondant à un instant serveur
datetime ToLocal(datetime serverTime)
  {
   return(serverTime+(long)ServerToLocalOffsetHours*3600);
  }

// Instant serveur correspondant à une heure locale du jour courant
datetime LocalHourToServer(int localHour)
  {
   return((datetime)(g_localDay*86400+(long)localHour*3600-(long)ServerToLocalOffsetHours*3600));
  }

// Heure locale courante (0-23)
int LocalHourNow()
  {
   MqlDateTime dt;
   TimeToStruct(ToLocal(TimeCurrent()),dt);
   return(dt.hour);
  }

//+------------------------------------------------------------------+
//| Reset complet de la machine à minuit heure locale                |
//+------------------------------------------------------------------+
void CheckDailyReset()
  {
   long ld=(long)(ToLocal(TimeCurrent())/86400);
   if(ld==g_localDay)
      return;
   g_localDay=ld;
   ResetDayState();
   RebuildToday();   // EA démarré en cours de journée : rejoue l'historique M5 du jour
  }

//+------------------------------------------------------------------+
//| Remise à zéro des variables journalières                         |
//+------------------------------------------------------------------+
void ResetDayState()
  {
   g_state=ST_BUILD_RANGE;
   g_haveRange=false;
   g_asiaHigh=0.0;
   g_asiaLow=0.0;
   g_rangeSizePts=0.0;
   g_rangeATRPct=0.0;
   g_sweepSide=0;
   g_sweepExtreme=0.0;
   g_sweepBarTime=0;
   g_confirmBarTime=0;
   g_tp1Price=0.0;
   g_tp1Done=false;
   g_initialRisk=0.0;
   g_doneReason="";
   g_lastSkip="";
   g_dayStartEquity=AccountInfoDouble(ACCOUNT_EQUITY);
   g_dailyPnL=ComputeDailyPnL();
   Print("AsianSweepReversal [INFO] Nouvelle journée locale — machine réinitialisée, équité de référence: ",
         DoubleToString(g_dayStartEquity,2));
  }

//+------------------------------------------------------------------+
//| Reconstruction de la journée depuis l'historique M5              |
//| (EA démarré/redémarré en cours de journée)                       |
//+------------------------------------------------------------------+
void RebuildToday()
  {
   // Rejoue les bougies M5 clôturées du jour jusqu'au shift 2 inclus.
   // Le shift 1 (dernière bougie clôturée) sera traité par le flux normal
   // au premier "nouvelle bougie" d'OnTick, ce qui permet une entrée à
   // l'heure si la confirmation tombe précisément dessus.
   datetime dayStartServer=(datetime)(g_localDay*86400-(long)ServerToLocalOffsetHours*3600);
   int startShift=iBarShift(_Symbol,PERIOD_M5,dayStartServer);
   if(startShift>=2)
     {
      for(int s=startShift;s>=2;s--)
        {
         if(g_state==ST_DONE)
            break;
         ProcessClosedBar(s);
        }
     }
   // Une confirmation survenue pendant l'absence de l'EA ne doit PAS être
   // tradée en retard : l'entrée n'est valide qu'à l'ouverture de la bougie
   // qui suit immédiatement la confirmation.
   if(g_state==ST_CONFIRMED)
      SetDone("confirmation survenue pendant l'absence de l'EA — trade manqué");

   // Un trade a déjà été pris aujourd'hui ? (un seul trade par jour, aucune exception)
   if(g_state!=ST_DONE && CountTradesToday()>0)
      SetDone("trade du jour déjà pris (détecté dans l'historique)");

   // Position encore ouverte avec notre magic : reprise de la gestion
   ulong tk=0;
   if(FindOurPosition(tk))
     {
      g_posTicket=tk;
      g_state=ST_IN_TRADE;
      long   type =PositionGetInteger(POSITION_TYPE);
      double entry=PositionGetDouble(POSITION_PRICE_OPEN);
      double sl   =PositionGetDouble(POSITION_SL);
      g_initialRisk=(sl>0.0)?MathAbs(entry-sl):0.0;
      if(g_haveRange)
        {
         g_tp1Price=(type==POSITION_TYPE_BUY)?g_asiaHigh:g_asiaLow;
         // Si le SL est déjà à/au-delà de l'entrée, le partiel TP1 a déjà eu lieu
         g_tp1Done=(sl>0.0 && ((type==POSITION_TYPE_BUY && sl>=entry) ||
                               (type==POSITION_TYPE_SELL && sl<=entry)));
        }
      else
        {
         g_tp1Done=true; // pas de niveau TP1 fiable : on laisse SL/TP existants faire le travail
         Print("AsianSweepReversal [ATTENTION] Position reprise sans range reconstruit — TP1 partiel désactivé");
        }
      Print("AsianSweepReversal [INFO] Position existante reprise (ticket ",tk,
            ", TP1 ",g_tp1Done?"déjà fait/désactivé":"actif",")");
     }
  }

//+------------------------------------------------------------------+
//| Traitement d'une bougie M5 clôturée (cœur de la détection)       |
//| Appelée avec shift=1 en live, et shift>=2 lors de la             |
//| reconstruction du jour. Zéro logique intrabar.                   |
//+------------------------------------------------------------------+
void ProcessClosedBar(int shift)
  {
   datetime barTime=iTime(_Symbol,PERIOD_M5,shift);
   if(barTime==0)
      return;
   // La bougie doit appartenir au jour local courant (protège des bougies de
   // la veille autour de minuit et des trous de week-end)
   long barLocalDay=(long)(ToLocal(barTime)/86400);
   if(barLocalDay!=g_localDay)
      return;
   MqlDateTime dt;
   TimeToStruct(ToLocal(barTime),dt);
   int h=dt.hour;

   // --- 1. Construction du range asiatique
   if(g_state==ST_BUILD_RANGE)
     {
      if(h>=AsiaStartHour && h<AsiaEndHour)
        {
         double bh=iHigh(_Symbol,PERIOD_M5,shift);
         double bl=iLow(_Symbol,PERIOD_M5,shift);
         if(bh>0.0 && bl>0.0)
           {
            if(!g_haveRange)
              {
               g_asiaHigh=bh;
               g_asiaLow=bl;
               g_haveRange=true;
              }
            else
              {
               g_asiaHigh=MathMax(g_asiaHigh,bh);
               g_asiaLow=MathMin(g_asiaLow,bl);
              }
            DrawRangeRect(barTime);
           }
        }
      else if(h>=AsiaEndHour)
         FreezeRange(); // gel du range -> ARMED ou DONE (filtre qualité)
     }

   // --- 2. Détection du sweep (fenêtre de chasse uniquement)
   //     (pas de "else" : la bougie qui gèle le range peut aussi être la
   //      première bougie de chasse quand AsiaEndHour == HuntStartHour)
   if(g_state==ST_ARMED)
     {
      if(h>=HuntEndHour)
        {
         SetDone("aucun sweep pendant la fenêtre de chasse");
         return;
        }
      if(h>=HuntStartHour)
        {
         double buf=SweepBufferPoints*_Point;
         bool up=iHigh(_Symbol,PERIOD_M5,shift)>g_asiaHigh+buf;
         bool dn=iLow(_Symbol,PERIOD_M5,shift)<g_asiaLow-buf;
         if(up && dn)
           {
            SetDone("les deux côtés balayés sur la même bougie — journée choppy");
            return;
           }
         if(up || dn)
           {
            g_sweepSide=up?1:-1;
            g_sweepExtreme=up?iHigh(_Symbol,PERIOD_M5,shift):iLow(_Symbol,PERIOD_M5,shift);
            g_sweepBarTime=barTime;
            g_state=ST_SWEEP_DETECTED;
            DrawSweepArrow(barTime,up);
            Print("AsianSweepReversal [SWEEP] Sweep du ",up?"HAUT":"BAS"," détecté à ",
                  TimeToString(barTime,TIME_DATE|TIME_MINUTES),
                  " — extrême ",DoubleToString(g_sweepExtreme,_Digits));
           }
        }
     }

   // --- 3. Confirmation du rejet (la bougie de sweep elle-même peut confirmer
   //        en mode CLOSE_BACK_INSIDE : mèche au-delà du range, clôture dedans)
   if(g_state==ST_SWEEP_DETECTED)
     {
      double buf=SweepBufferPoints*_Point;

      // Côté opposé balayé avant confirmation -> journée choppy, pas de trade
      if(g_sweepSide>0 && iLow(_Symbol,PERIOD_M5,shift)<g_asiaLow-buf)
        {
         SetDone("côté opposé balayé avant confirmation — journée choppy");
         return;
        }
      if(g_sweepSide<0 && iHigh(_Symbol,PERIOD_M5,shift)>g_asiaHigh+buf)
        {
         SetDone("côté opposé balayé avant confirmation — journée choppy");
         return;
        }

      // L'extrême du sweep peut s'étendre tant que le rejet n'est pas confirmé
      // (le SL structurel doit couvrir toute la mèche de la manipulation)
      if(g_sweepSide>0)
         g_sweepExtreme=MathMax(g_sweepExtreme,iHigh(_Symbol,PERIOD_M5,shift));
      else
         g_sweepExtreme=MathMin(g_sweepExtreme,iLow(_Symbol,PERIOD_M5,shift));

      // Test de confirmation
      bool confirmed=false;
      if(ConfirmMode==CLOSE_BACK_INSIDE)
        {
         confirmed=(g_sweepSide>0) ? (iClose(_Symbol,PERIOD_M5,shift)<g_asiaHigh)
                                   : (iClose(_Symbol,PERIOD_M5,shift)>g_asiaLow);
        }
      else
         confirmed=CheckChoch(shift);

      if(confirmed)
        {
         g_state=ST_CONFIRMED;
         g_confirmBarTime=barTime;
         DrawConfirmMarker(barTime,iClose(_Symbol,PERIOD_M5,shift));
         Print("AsianSweepReversal [CONFIRMATION] Rejet confirmé (",
               ConfirmMode==CLOSE_BACK_INSIDE?"clôture dans le range":"CHoCH",
               ") — entrée ",g_sweepSide>0?"SELL":"BUY"," à l'ouverture de la bougie suivante");
         return;
        }

      // Timeout : pas de confirmation -> vrai breakout probable
      int barsSince=(int)((barTime-g_sweepBarTime)/PeriodSeconds(PERIOD_M5));
      if(barsSince>=ConfirmTimeoutBars)
         SetDone(StringFormat("timeout de confirmation (%d bougies) — vrai breakout probable",ConfirmTimeoutBars));
     }
  }

//+------------------------------------------------------------------+
//| Gel du range à AsiaEndHour + filtre qualité vs ATR(14) Daily     |
//+------------------------------------------------------------------+
void FreezeRange()
  {
   if(!g_haveRange)
     {
      SetDone("aucune bougie asiatique disponible (historique M5 manquant)");
      return;
     }
   double atrD1=GetATRD1();
   if(atrD1<=0.0)
     {
      SetDone("ATR Daily indisponible — filtre qualité impossible");
      return;
     }
   double size=g_asiaHigh-g_asiaLow;
   g_rangeSizePts=size/_Point;
   g_rangeATRPct=size/atrD1*100.0;

   if(size<RangeMinATRPct*atrD1)
     {
      SetDone(StringFormat("range trop petit (%.0f pts = %.0f%% ATR D1, min %.0f%%)",
              g_rangeSizePts,g_rangeATRPct,RangeMinATRPct*100.0));
      return;
     }
   if(size>RangeMaxATRPct*atrD1)
     {
      SetDone(StringFormat("range trop grand (%.0f pts = %.0f%% ATR D1, max %.0f%%)",
              g_rangeSizePts,g_rangeATRPct,RangeMaxATRPct*100.0));
      return;
     }

   // Filtre news optionnel : news USD à fort impact pendant la fenêtre de chasse
   if(UseNewsFilter && HasHighImpactNewsInHunt())
     {
      SetDone("news USD à fort impact pendant la fenêtre de chasse");
      return;
     }

   g_state=ST_ARMED;
   DrawRangeLines();
   Print(StringFormat("AsianSweepReversal [ARMED] Range figé: %s / %s (%.0f pts = %.0f%% ATR D1) — chasse au sweep %02dh-%02dh",
         DoubleToString(g_asiaHigh,_Digits),DoubleToString(g_asiaLow,_Digits),
         g_rangeSizePts,g_rangeATRPct,HuntStartHour,HuntEndHour));
  }

//+------------------------------------------------------------------+
//| CHoCH : cassure en clôture du dernier swing opposé (fractale     |
//| 1/1) formé depuis le début du sweep                              |
//+------------------------------------------------------------------+
bool CheckChoch(int shift)
  {
   int sweepShift=iBarShift(_Symbol,PERIOD_M5,g_sweepBarTime);
   if(sweepShift<=shift)
      return(false); // aucune bougie complète entre le sweep et maintenant
   if(g_sweepSide>0)
     {
      // Sweep du haut -> on cherche la cassure du dernier swing low
      for(int k=shift+1;k<sweepShift;k++)
        {
         double lk=iLow(_Symbol,PERIOD_M5,k);
         if(lk>0.0 && lk<iLow(_Symbol,PERIOD_M5,k+1) && lk<iLow(_Symbol,PERIOD_M5,k-1))
            return(iClose(_Symbol,PERIOD_M5,shift)<lk); // premier trouvé = plus récent
        }
     }
   else
     {
      // Sweep du bas -> cassure du dernier swing high
      for(int k=shift+1;k<sweepShift;k++)
        {
         double hk=iHigh(_Symbol,PERIOD_M5,k);
         if(hk>0.0 && hk>iHigh(_Symbol,PERIOD_M5,k+1) && hk>iHigh(_Symbol,PERIOD_M5,k-1))
            return(iClose(_Symbol,PERIOD_M5,shift)>hk);
        }
     }
   return(false);
  }

//+------------------------------------------------------------------+
//| Veto biais H4 : interdit le fade contre une tendance violente    |
//| (prix à > H4_BIAS_ATR_MULT × ATR H4 de l'EMA50 H4 ET 3 dernières |
//| bougies H4 dans le sens de la tendance)                          |
//+------------------------------------------------------------------+
bool H4VetoBlocks(int dir)
  {
   double ema[1];
   if(CopyBuffer(g_emaH4,0,1,1,ema)!=1)
      return(false); // historique H4 insuffisant -> veto inactif
   double atrh[1];
   if(CopyBuffer(g_atrH4,0,1,1,atrh)!=1 || atrh[0]<=0.0)
      return(false);
   double c=iClose(_Symbol,PERIOD_H4,1);
   if(c<=0.0)
      return(false);

   bool threeBull=true,threeBear=true;
   for(int i=1;i<=3;i++)
     {
      double o=iOpen(_Symbol,PERIOD_H4,i);
      double cl=iClose(_Symbol,PERIOD_H4,i);
      if(o<=0.0 || cl<=0.0)
         return(false); // données manquantes -> veto inactif
      if(cl<=o) threeBull=false;
      if(cl>=o) threeBear=false;
     }

   // Vendre (fade d'un sweep haut) interdit en forte tendance haussière
   if(dir<0 && c>ema[0]+H4_BIAS_ATR_MULT*atrh[0] && threeBull)
      return(true);
   // Acheter (fade d'un sweep bas) interdit en forte tendance baissière
   if(dir>0 && c<ema[0]-H4_BIAS_ATR_MULT*atrh[0] && threeBear)
      return(true);
   return(false);
  }

//+------------------------------------------------------------------+
//| Entrée market à l'ouverture de la bougie suivant la confirmation |
//+------------------------------------------------------------------+
void TryEnter()
  {
   // La fenêtre d'entrée est UNIQUEMENT la bougie qui suit la confirmation
   datetime cur=iTime(_Symbol,PERIOD_M5,0);
   if(cur>g_confirmBarTime+PeriodSeconds(PERIOD_M5))
     {
      SetDone("fenêtre d'entrée manquée après confirmation (spread/ordre refusé trop longtemps)");
      return;
     }

   int dir=(g_sweepSide>0)?-1:1; // sens OPPOSÉ au sweep

   if(SymbolInfoInteger(_Symbol,SYMBOL_TRADE_MODE)!=SYMBOL_TRADE_MODE_FULL)
     {
      SetDone("marché fermé ou trading restreint à l'entrée");
      return;
     }
   if(!TerminalInfoInteger(TERMINAL_TRADE_ALLOWED) || !MQLInfoInteger(MQL_TRADE_ALLOWED))
     {
      SetDone("trading algorithmique désactivé dans le terminal");
      return;
     }

   // Veto biais H4 (anti-tendance)
   if(UseH4BiasVeto && H4VetoBlocks(dir))
     {
      SetDone("veto H4 — tendance violente contre le fade");
      return;
     }

   // Spread : on retente au tick suivant tant que la bougie d'entrée est valide
   long spread=SymbolInfoInteger(_Symbol,SYMBOL_SPREAD);
   if(spread>MaxSpreadPoints)
     {
      SetSkip(StringFormat("spread trop élevé à l'entrée (%d > %d points) — nouvelle tentative",(int)spread,MaxSpreadPoints));
      return; // reste en CONFIRMED
     }

   double ask=SymbolInfoDouble(_Symbol,SYMBOL_ASK);
   double bid=SymbolInfoDouble(_Symbol,SYMBOL_BID);
   double entry=(dir>0)?ask:bid;

   // SL structurel : au-delà de l'extrême de la mèche du sweep
   double sl=(dir>0)?g_sweepExtreme-SLBufferPoints*_Point
                    :g_sweepExtreme+SLBufferPoints*_Point;
   double slDist=MathAbs(entry-sl);
   long stopsLevel=SymbolInfoInteger(_Symbol,SYMBOL_TRADE_STOPS_LEVEL);
   double minDist=stopsLevel*_Point;
   if(slDist<minDist || slDist<=0.0)
     {
      SetDone(StringFormat("SL structurel trop proche (%.1f pts < stops level %d)",slDist/_Point,(int)stopsLevel));
      return;
     }

   // TP2 : RR × risque, plafonné au high/low de la veille si plus proche
   // (en D1 la bougie 1 est le dernier jour tradé : le lundi, c'est vendredi)
   double tp=(dir>0)?entry+RiskReward*slDist:entry-RiskReward*slDist;
   double prevHigh=iHigh(_Symbol,PERIOD_D1,1);
   double prevLow =iLow(_Symbol,PERIOD_D1,1);
   if(dir>0 && prevHigh>0.0 && prevHigh<tp && prevHigh>entry)
      tp=prevHigh;
   if(dir<0 && prevLow>0.0 && prevLow>tp && prevLow<entry)
      tp=prevLow;
   if(MathAbs(tp-entry)<minDist)
      tp=(dir>0)?entry+RiskReward*slDist:entry-RiskReward*slDist; // plafond trop proche : retour au TP RR

   double lot=CalcLot(slDist,dir,entry);
   if(lot<=0.0)
     {
      SetDone("lot invalide — trade annulé");
      return;
     }

   double slN=NormalizeDouble(sl,_Digits);
   double tpN=NormalizeDouble(tp,_Digits);
   bool sent=(dir>0)?trade.Buy(lot,_Symbol,0.0,slN,tpN,"AsianSweepReversal")
                    :trade.Sell(lot,_Symbol,0.0,slN,tpN,"AsianSweepReversal");
   if(sent && RetcodeOK())
     {
      g_state=ST_IN_TRADE;
      g_initialRisk=slDist;
      g_tp1Price=(dir>0)?g_asiaHigh:g_asiaLow; // côté opposé du range
      g_tp1Done=false;
      g_lastSkip="";
      PrintFormat("AsianSweepReversal [TRADE] %s market %.2f lot @ %s | SL=%s TP2=%s | TP1 (partiel 50%%)=%s",
                  dir>0?"BUY":"SELL",lot,DoubleToString(entry,_Digits),
                  DoubleToString(slN,_Digits),DoubleToString(tpN,_Digits),
                  DoubleToString(g_tp1Price,_Digits));
      return;
     }

   // Ordre refusé : requote/prix changé -> on retente au tick suivant,
   // sinon (invalid stops, pas d'argent, etc.) -> journée terminée
   uint rc=trade.ResultRetcode();
   PrintFormat("AsianSweepReversal [ERREUR] Ordre refusé — retcode=%d (%s)",rc,trade.ResultRetcodeDescription());
   if(rc!=TRADE_RETCODE_REQUOTE && rc!=TRADE_RETCODE_PRICE_CHANGED && rc!=TRADE_RETCODE_PRICE_OFF)
      SetDone("ordre market refusé définitivement — voir le journal");
  }

//+------------------------------------------------------------------+
//| Gestion de position à chaque tick : TP1 partiel + BE, clôture    |
//| forcée à ForceCloseHour                                          |
//+------------------------------------------------------------------+
void ManagePosition()
  {
   if(!PositionSelectByTicket(g_posTicket))
      return;

   long   type =PositionGetInteger(POSITION_TYPE);
   double vol  =PositionGetDouble(POSITION_VOLUME);
   double entry=PositionGetDouble(POSITION_PRICE_OPEN);
   double sl   =PositionGetDouble(POSITION_SL);
   double tp   =PositionGetDouble(POSITION_TP);

   // --- Sortie temporelle : clôture forcée à ForceCloseHour heure locale
   if(LocalHourNow()>=ForceCloseHour)
     {
      if(trade.PositionClose(g_posTicket))
         Print("AsianSweepReversal [GESTION] Clôture forcée à ",ForceCloseHour,"h locale");
      else
         Print("AsianSweepReversal [ERREUR] Clôture forcée refusée — retcode=",
               trade.ResultRetcode()," (",trade.ResultRetcodeDescription(),")");
      return;
     }

   // --- TP1 : côté opposé du range -> partiel 50% + breakeven
   if(!g_tp1Done && g_tp1Price>0.0)
     {
      double bid=SymbolInfoDouble(_Symbol,SYMBOL_BID);
      double ask=SymbolInfoDouble(_Symbol,SYMBOL_ASK);
      bool hit=(type==POSITION_TYPE_BUY)?(bid>=g_tp1Price):(ask<=g_tp1Price);
      if(!hit)
         return;

      double minLot=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_MIN);
      double step  =SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_STEP);
      if(step<=0.0)
         step=0.01;
      int stepDigits=0;
      double s=step;
      while(s<1.0 && stepDigits<8)
        {
         s*=10.0;
         stepDigits++;
        }
      double half=NormalizeDouble(MathFloor(vol*0.5/step)*step,stepDigits);
      double remaining=NormalizeDouble(vol-half,stepDigits);

      // Volume insécable : tout clôturer à TP1
      if(half<minLot || remaining<minLot)
        {
         if(trade.PositionClose(g_posTicket))
            Print("AsianSweepReversal [TP1] Volume insécable — position entièrement clôturée à TP1");
         else
            Print("AsianSweepReversal [ERREUR] Clôture TP1 refusée — retcode=",
                  trade.ResultRetcode()," (",trade.ResultRetcodeDescription(),")");
         return;
        }

      if(!trade.PositionClosePartial(g_posTicket,half))
        {
         Print("AsianSweepReversal [ERREUR] Clôture partielle TP1 refusée — retcode=",
               trade.ResultRetcode()," (",trade.ResultRetcodeDescription(),")");
         return; // on retentera au tick suivant
        }
      Print("AsianSweepReversal [TP1] Partiel de ",DoubleToString(half,stepDigits),
            " lot clôturé au côté opposé du range (",DoubleToString(g_tp1Price,_Digits),")");

      // Passage du SL à breakeven (+ petit buffer)
      double newSL=(type==POSITION_TYPE_BUY)?entry+BEBufferPoints*_Point
                                            :entry-BEBufferPoints*_Point;
      newSL=NormalizeDouble(newSL,_Digits);
      bool better=(type==POSITION_TYPE_BUY)?(sl==0.0 || newSL>sl):(sl==0.0 || newSL<sl);
      if(better)
        {
         if(trade.PositionModify(g_posTicket,newSL,tp))
            Print("AsianSweepReversal [GESTION] SL passé à breakeven: ",DoubleToString(newSL,_Digits));
         else
            Print("AsianSweepReversal [ERREUR] Passage à breakeven refusé — retcode=",
                  trade.ResultRetcode()," (",trade.ResultRetcodeDescription(),")");
        }
      g_tp1Done=true;
     }
  }

//+------------------------------------------------------------------+
//| Lecture de l'ATR(14) Daily (dernier jour complet)                |
//+------------------------------------------------------------------+
double GetATRD1()
  {
   double buf[1];
   if(CopyBuffer(g_atrD1,0,1,1,buf)!=1)
      return(0.0);
   return(buf[0]);
  }

//+------------------------------------------------------------------+
//| Filtre news : événement USD à fort impact (NFP/CPI/FOMC…)        |
//| pendant la fenêtre de chasse du jour                             |
//| (calendrier indisponible dans le testeur -> renvoie false)       |
//+------------------------------------------------------------------+
bool HasHighImpactNewsInHunt()
  {
   MqlCalendarValue values[];
   datetime from=LocalHourToServer(HuntStartHour);
   datetime to  =LocalHourToServer(HuntEndHour);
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
//| Calcul du lot par % de risque de l'équité                        |
//| Normalisation VOLUME_MIN/MAX/STEP + valeur réelle du tick        |
//+------------------------------------------------------------------+
double CalcLot(double slDistPrice,int dir,double price)
  {
   double tickValue=SymbolInfoDouble(_Symbol,SYMBOL_TRADE_TICK_VALUE);
   double tickSize =SymbolInfoDouble(_Symbol,SYMBOL_TRADE_TICK_SIZE);
   if(tickValue<=0.0 || tickSize<=0.0 || slDistPrice<=0.0)
     {
      Print("AsianSweepReversal [ERREUR] Valeurs de tick invalides pour le calcul du lot");
      return(0.0);
     }

   double riskMoney =AccountInfoDouble(ACCOUNT_EQUITY)*RiskPercent/100.0;
   double lossPerLot=slDistPrice/tickSize*tickValue;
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
      Print("AsianSweepReversal [ATTENTION] Lot calculé < volume min — utilisation du volume min (risque réel > ",
            DoubleToString(RiskPercent,2),"%)");
      lot=minLot;
     }
   if(lot>maxLot)
      lot=maxLot;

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
         double reduced=MathFloor(lot*(freeMargin/margin)*0.95/step)*step;
         if(reduced<minLot)
           {
            Print("AsianSweepReversal [ERREUR] Marge libre insuffisante même pour le volume min — trade annulé");
            return(0.0);
           }
         lot=NormalizeDouble(reduced,stepDigits);
         Print("AsianSweepReversal [ATTENTION] Lot réduit à ",DoubleToString(lot,stepDigits)," (marge insuffisante)");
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
//| Compteurs journaliers (par magic, depuis minuit heure locale)    |
//+------------------------------------------------------------------+
datetime DayStartServer()
  {
   return((datetime)(g_localDay*86400-(long)ServerToLocalOffsetHours*3600));
  }

int CountTradesToday()
  {
   if(!HistorySelect(DayStartServer(),TimeCurrent()+60))
      return(0);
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

double ComputeDailyPnL()
  {
   if(!HistorySelect(DayStartServer(),TimeCurrent()+60))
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
//| Recherche de notre position (une seule à la fois, par magic)     |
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
//| Passage en DONE avec raison loggée (journée skippée/terminée)    |
//+------------------------------------------------------------------+
void SetDone(string reason)
  {
   g_state=ST_DONE;
   g_doneReason=reason;
   Print("AsianSweepReversal [DONE] ",reason);
  }

//+------------------------------------------------------------------+
//| Journalisation d'un skip transitoire (dédoublonné)               |
//+------------------------------------------------------------------+
void SetSkip(string reason)
  {
   if(reason!=g_lastSkip)
      Print("AsianSweepReversal [SKIP] ",reason);
   g_lastSkip=reason;
  }

//+------------------------------------------------------------------+
//| Affichage : rectangle du range, lignes, flèches                  |
//+------------------------------------------------------------------+
string DayTag()
  {
   return(TimeToString(DayStartServer(),TIME_DATE));
  }

// Rectangle gris sur le range asiatique (mis à jour à chaque bougie asiatique)
void DrawRangeRect(datetime lastBarTime)
  {
   string name=OBJ_PREFIX+"RANGE_"+DayTag();
   datetime t1=LocalHourToServer(AsiaStartHour);
   datetime t2=lastBarTime+PeriodSeconds(PERIOD_M5);
   ObjectDelete(0,name);
   if(ObjectCreate(0,name,OBJ_RECTANGLE,0,t1,g_asiaHigh,t2,g_asiaLow))
     {
      ObjectSetInteger(0,name,OBJPROP_COLOR,clrSilver);
      ObjectSetInteger(0,name,OBJPROP_FILL,true);
      ObjectSetInteger(0,name,OBJPROP_BACK,true);
     }
  }

// Lignes asiaHigh/asiaLow prolongées de la fin de la session asiatique
// jusqu'à la fin de la fenêtre de chasse
void DrawRangeLines()
  {
   datetime t1=LocalHourToServer(AsiaEndHour);
   datetime t2=LocalHourToServer(HuntEndHour);
   string nameH=OBJ_PREFIX+"HIGH_"+DayTag();
   string nameL=OBJ_PREFIX+"LOW_"+DayTag();
   ObjectDelete(0,nameH);
   ObjectDelete(0,nameL);
   if(ObjectCreate(0,nameH,OBJ_TREND,0,t1,g_asiaHigh,t2,g_asiaHigh))
     {
      ObjectSetInteger(0,nameH,OBJPROP_COLOR,clrDimGray);
      ObjectSetInteger(0,nameH,OBJPROP_WIDTH,2);
      ObjectSetInteger(0,nameH,OBJPROP_RAY_RIGHT,false);
     }
   if(ObjectCreate(0,nameL,OBJ_TREND,0,t1,g_asiaLow,t2,g_asiaLow))
     {
      ObjectSetInteger(0,nameL,OBJPROP_COLOR,clrDimGray);
      ObjectSetInteger(0,nameL,OBJPROP_WIDTH,2);
      ObjectSetInteger(0,nameL,OBJPROP_RAY_RIGHT,false);
     }
  }

// Flèche au sweep : flèche vers le bas au-dessus d'un sweep du haut
// (on va vendre), flèche vers le haut sous un sweep du bas
void DrawSweepArrow(datetime t,bool sweepUp)
  {
   string name=OBJ_PREFIX+"SWEEP_"+DayTag();
   double atrD1=GetATRD1();
   double offset=(atrD1>0.0)?0.03*atrD1:20*_Point;
   ObjectDelete(0,name);
   if(sweepUp)
     {
      if(ObjectCreate(0,name,OBJ_ARROW_DOWN,0,t,g_sweepExtreme+offset))
        {
         ObjectSetInteger(0,name,OBJPROP_COLOR,clrOrange);
         ObjectSetInteger(0,name,OBJPROP_WIDTH,2);
        }
     }
   else
     {
      if(ObjectCreate(0,name,OBJ_ARROW_UP,0,t,g_sweepExtreme-offset))
        {
         ObjectSetInteger(0,name,OBJPROP_COLOR,clrOrange);
         ObjectSetInteger(0,name,OBJPROP_WIDTH,2);
        }
     }
  }

// Marqueur à la confirmation du rejet
void DrawConfirmMarker(datetime t,double price)
  {
   string name=OBJ_PREFIX+"CONF_"+DayTag();
   ObjectDelete(0,name);
   if(ObjectCreate(0,name,OBJ_ARROW_CHECK,0,t,price))
     {
      ObjectSetInteger(0,name,OBJPROP_COLOR,clrAqua);
      ObjectSetInteger(0,name,OBJPROP_WIDTH,2);
     }
  }

//+------------------------------------------------------------------+
//| Comment() : état de la machine et statistiques du jour           |
//+------------------------------------------------------------------+
void UpdateComment()
  {
   string stateTxt;
   switch(g_state)
     {
      case ST_BUILD_RANGE:    stateTxt="BUILD_RANGE";    break;
      case ST_ARMED:          stateTxt="ARMED";          break;
      case ST_SWEEP_DETECTED: stateTxt="SWEEP_DETECTED"; break;
      case ST_CONFIRMED:      stateTxt="CONFIRMED";      break;
      case ST_IN_TRADE:       stateTxt="IN_TRADE";       break;
      default:                stateTxt="DONE";           break;
     }

   string rangeTxt="en construction";
   if(g_haveRange && g_rangeSizePts>0.0)
      rangeTxt=StringFormat("%.0f pts (%.0f%% ATR D1)",g_rangeSizePts,g_rangeATRPct);
   else if(g_haveRange)
      rangeTxt=StringFormat("%.0f pts (en construction)",(g_asiaHigh-g_asiaLow)/_Point);

   string sideTxt=(g_sweepSide>0)?"HAUT (fade SELL)":(g_sweepSide<0)?"BAS (fade BUY)":"—";
   string tradeTxt=(g_state==ST_IN_TRADE)?(g_tp1Done?"en cours (TP1 fait, SL à BE)":"en cours (avant TP1)")
                   :(g_state==ST_DONE && g_doneReason!="")?g_doneReason:"—";
   string currency=AccountInfoString(ACCOUNT_CURRENCY);

   Comment(StringFormat(
      "═══ AsianSweepReversal — %s M5 ═══\n"
      "État          : %s\n"
      "Range asiatique (%02dh-%02dh) : %s\n"
      "Côté sweepé   : %s\n"
      "Statut trade  : %s\n"
      "P&L du jour   : %.2f %s",
      _Symbol,stateTxt,AsiaStartHour,AsiaEndHour,rangeTxt,sideTxt,tradeTxt,
      g_dailyPnL,currency));
  }
//+------------------------------------------------------------------+
