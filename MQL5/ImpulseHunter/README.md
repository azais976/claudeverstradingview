# ImpulseHunter — EA MQL5 pour XAUUSD M5

Expert Advisor qui détecte des impulsions violentes à la clôture des bougies M5 et trade la continuation (mode `AGGRESSIVE`) ou le retracement (mode `SNIPER`). Détection 100 % sur bougies clôturées (zéro repaint) ; seule la gestion de position (breakeven, trailing, sorties) tourne à chaque tick.

Machine à états : `SCAN → IMPULSE_DETECTED → WAIT_PULLBACK → IN_TRADE → MANAGE → FLAT`.

## Installation

1. Ouvrir MetaEditor (F4 depuis MT5), copier `ImpulseHunter.mq5` dans `MQL5/Experts/`.
2. Compiler (F7) — aucune dépendance externe, seule la librairie standard `<Trade\Trade.mqh>` est utilisée.
3. Attacher l'EA sur un graphique **XAUUSD M5** et autoriser le trading algorithmique.
4. Régler `ServerToLocalOffsetHours` : nombre d'heures à **ajouter** à l'heure du serveur MT5 pour obtenir UTC+4 (La Réunion). Exemple : serveur en UTC+3 → mettre `1` ; serveur en UTC+2 → mettre `2`. Vérifiable en comparant l'horloge du terminal MT5 avec l'heure locale.

## Les 6 paramètres à optimiser en priorité (Strategy Tester)

Tous les autres réglages sont volontairement fixes ou on/off pour limiter l'overfitting.

| Paramètre | Défaut | Plage suggérée | Pas |
|---|---|---|---|
| `ImpulseATRMult` | 1.5 | 1.0 → 2.5 | 0.25 |
| `MinScore` | 3 | 2 → 4 | 1 |
| `RiskReward` | 1.8 | 1.2 → 3.0 | 0.2 |
| `RetracePct` | 50 | 30 → 70 | 10 |
| `OverextATRMult` | 3.0 | 2.0 → 4.0 | 0.5 |
| `StagnationBars` | 12 | 6 → 24 | 3 |

Conseils : mode « Every tick based on real ticks », minimum 12 mois d'historique, puis validation hors échantillon (walk-forward) sur une période non optimisée.

## Réglages de départ recommandés — XAUUSD M5

- `EntryMode` : `SNIPER` avec `SniperReference = SNIPER_RETRACE` (meilleur prix moyen ; passer en `AGGRESSIVE` si trop d'ordres expirent sans exécution)
- `RiskPercent` : 0.5 % — `MaxSpreadPoints` : 40 — `MinATRPoints` : 100
- `UseBiasFilter` : activé — `UseNewsFilter` : désactivé (le calendrier économique ne fonctionne pas dans le Strategy Tester ; à activer en démo/réel)
- `UseLiquidityVeto` et `UseStructureTrailing` : désactivés au départ, à tester ensuite
- Garde-fous : 3 trades/jour max, stop journalier à −2 % de l'équité

## Limites connues

- **Kill zones dépendantes de l'offset** : si le broker change d'heure (DST), `ServerToLocalOffsetHours` doit être ajusté manuellement.
- **Filtre news inopérant dans le testeur** : `CalendarValueHistory` n'est pas disponible en backtest — les résultats de backtest incluent donc les trades pris pendant les news.
- **Stop journalier sur P&L réalisé uniquement** : une position ouverte en forte perte flottante ne déclenche pas le blocage tant qu'elle n'est pas clôturée.
- **Spread et slippage** : calibré pour un compte à spread raisonnable sur l'or ; en compte cent ou spread élevé, les résultats se dégradent vite (le filtre `MaxSpreadPoints` aide mais ne compense pas).
- **Biais M15 simple** (EMA50 + deux swings fractals) : il peut rester `NEUTRE` longtemps en range et bloquer tous les trades — c'est voulu, mais cela réduit la fréquence des signaux (souvent < 1 trade/jour).
- **Reprise après redémarrage** : la valeur de 1R est reconstruite depuis le TP de la position ; si le TP a été modifié manuellement, le breakeven et la sortie temporelle utiliseront une estimation approximative.
- Pas de gestion multi-symboles ni de martingale/grille — une seule position à la fois, par conception.
