# AsianSweepReversal — EA MQL5 pour XAUUSD M5

Expert Advisor qui exploite le faux breakout du range asiatique à l'ouverture de Londres (Judas swing) : construction du range de la session asiatique (04h–11h UTC+4), attente d'un sweep d'un côté du range pendant la fenêtre de chasse (11h–14h), confirmation de rejet, puis entrée dans le sens **opposé** au sweep. **Un seul trade par jour, aucune exception.**

Machine à états : `BUILD_RANGE → ARMED → SWEEP_DETECTED → CONFIRMED → IN_TRADE → DONE` (reset à minuit heure locale). Détection 100 % sur bougies M5 clôturées (zéro repaint) ; seule la gestion de position (TP1 partiel, breakeven, clôture forcée) tourne à chaque tick.

## Installation

1. Ouvrir MetaEditor (F4 depuis MT5), copier `AsianSweepReversal.mq5` dans `MQL5/Experts/`.
2. Compiler (F7) — aucune dépendance externe, seule la librairie standard `<Trade\Trade.mqh>` est utilisée.
3. Attacher l'EA sur un graphique **XAUUSD M5** et autoriser le trading algorithmique.
4. Régler `ServerToLocalOffsetHours` : nombre d'heures à **ajouter** à l'heure du serveur MT5 pour obtenir UTC+4 (La Réunion). Serveur en UTC+3 → `1` ; serveur en UTC+2 → `2`. Toutes les fenêtres horaires (session asiatique, chasse, clôture forcée) dépendent de ce réglage : le vérifier en premier.

## Les 4 paramètres à optimiser en priorité (Strategy Tester)

Tout le reste est volontairement fixe ou on/off (anti-overfitting). Les bornes du range comptent pour un seul paramètre (un couple).

| Paramètre | Défaut | Plage suggérée | Pas |
|---|---|---|---|
| `SweepBufferPoints` | 30 | 10 → 80 | 10 |
| `RangeMinATRPct` / `RangeMaxATRPct` | 0.3 / 1.2 | 0.2→0.5 / 0.8→1.5 | 0.1 |
| `ConfirmTimeoutBars` | 6 | 3 → 12 | 3 |
| `RiskReward` | 2.0 | 1.5 → 3.0 | 0.25 |

Conseils : mode « Every tick based on real ticks », minimum 12 mois d'historique (il n'y a au mieux qu'un trade par jour, il faut du volume de journées), puis validation hors échantillon sur une période non optimisée.

## Réglages de départ recommandés — XAUUSD M5

- `ConfirmMode` : `CLOSE_BACK_INSIDE` (le plus robuste ; `CHOCH` entre plus tard mais filtre mieux les rejets mous)
- `UseH4BiasVeto` : activé — c'est la principale protection contre les journées de tendance forte
- `UseNewsFilter` : désactivé (le calendrier économique ne fonctionne pas dans le Strategy Tester ; à activer en démo/réel)
- `RiskPercent` : 0.5 % — `MaxSpreadPoints` : 40 — `ForceCloseHour` : 20h
- Stop journalier : −2 % de l'équité de début de journée

## Limites connues

- **Journées de tendance forte** : le talon d'Achille de la stratégie. Un « sweep » qui est en réalité un vrai breakout coûte un SL entier. Le veto H4 et le timeout de confirmation réduisent la casse mais ne l'éliminent pas — attendez-vous à des séries de pertes lors des semaines de tendance directionnelle sur l'or.
- **Jours de news (NFP, CPI, FOMC)** : les sweeps de news ne respectent aucune structure. Le filtre news intégré est inopérant en backtest (`CalendarValueHistory` indisponible dans le testeur) — les résultats de backtest incluent donc ces journées. En réel, activer `UseNewsFilter` ou couper l'EA manuellement ces jours-là.
- **Dépendance à l'offset horaire** : si le broker change d'heure (DST), `ServerToLocalOffsetHours` doit être ajusté manuellement, sinon le range et la fenêtre de chasse sont décalés d'une heure.
- **Stop journalier sur P&L réalisé uniquement** : une position ouverte en perte flottante ne déclenche pas le blocage tant qu'elle n'est pas clôturée (avec un seul trade/jour, l'impact est limité).
- **Reprise en cours de journée** : l'EA reconstruit le range et l'état depuis l'historique M5 du jour, mais une confirmation survenue pendant son absence n'est **pas** tradée en retard (journée marquée DONE) — c'est voulu.
- Fréquence faible par conception : beaucoup de journées finissent en DONE sans trade (range hors bornes, pas de sweep, timeout, double sweep). C'est le filtre qui fait la stratégie.

## Cohabitation avec un autre EA (magic numbers)

`AsianSweepReversal` utilise le magic number **20260714** par défaut, différent de celui d'`ImpulseHunter` (**20260713**). Les deux EA peuvent tourner sur le même compte, y compris sur le même symbole : chacun ne voit, ne compte et ne gère que ses propres positions et son propre P&L journalier (positions, historique des deals et garde-fous filtrés par magic). Si vous ajoutez d'autres EA, donnez à chacun un magic unique et vérifiez que le risque cumulé par jour (0.5 % + 0.5 % + stops journaliers respectifs) reste compatible avec votre tolérance globale.
