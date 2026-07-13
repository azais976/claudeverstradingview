# ImpulseHunter — Stratégie Pine Script pour TradingView (XAUUSD M5)

Portage TradingView de l'EA MQL5 `ImpulseHunter` (voir `MQL5/ImpulseHunter/`). Même logique : détection d'impulsions violentes à la clôture des bougies M5 (corps ≥ multiple d'ATR, clôture dans les 20 % extrêmes, FVG, BOS), biais M15, vetos de sur-extension et de liquidité, entrée en continuation (`AGGRESSIVE`) ou sur retracement (`SNIPER`), breakeven à +1R, sortie temporelle et garde-fous journaliers.

## Installation

1. Ouvrir TradingView sur un graphique **XAUUSD en 5 minutes** (OANDA:XAUUSD, FXCM:XAUUSD…).
2. Ouvrir l'éditeur Pine (`Pine Editor` en bas de l'écran), coller le contenu de `ImpulseHunter.pine`, cliquer **Add to chart**.
3. Ouvrir l'onglet **Strategy Tester** pour voir les résultats du backtest.
4. Dans *Propriétés* de la stratégie, régler le capital initial, la commission et le slippage selon votre broker — les valeurs par défaut sont neutres.

> Si vous utilisez le serveur MCP TradingView de ce dépôt, le script peut aussi être injecté directement avec `pine_set_source` puis compilé avec `pine_smart_compile`.

## Les 6 paramètres à optimiser en priorité

TradingView n'a pas d'optimiseur natif : tester manuellement (ou via *Deep Backtesting*) quelques combinaisons de ces 6 entrées, tout le reste est volontairement fixe ou on/off (anti-overfitting).

| Paramètre | Défaut | Plage suggérée |
|---|---|---|
| Corps mini de l'impulsion (× ATR14) | 1.5 | 1.0 → 2.5 |
| Score minimum (sur 4) | 3 | 2 → 4 |
| Ratio TP/SL (RR fixe) | 1.8 | 1.2 → 3.0 |
| % de retracement sniper | 50 | 30 → 70 |
| Veto sur-extension (× ATR) | 3.0 | 2.0 → 4.0 |
| Sortie temporelle (bougies) | 12 | 6 → 24 |

## Réglages de départ recommandés — XAUUSD M5

- Mode d'entrée : `SNIPER` avec référence `RETRACE` (passer en `AGGRESSIVE` si trop d'ordres expirent sans exécution)
- Risque par trade : 0.5 % — ATR minimum : 100 ticks — filtre biais M15 : activé
- Veto liquidité et trailing structure : désactivés au départ
- Garde-fous : 3 trades/jour max, stop journalier à −2 %

## Différences avec la version MT5

- **Pas de filtre de spread ni de filtre news** : Pine Script n'a accès ni au spread en temps réel ni au calendrier économique. Compenser avec la commission/slippage dans les propriétés de la stratégie, et éviter le trading auto pendant les news en réel.
- **Kill zones sans offset serveur** : TradingView connaît les fuseaux IANA — le script utilise directement `Indian/Reunion` (UTC+4), aucun réglage d'offset n'est nécessaire.
- **Gestion à la clôture des bougies** : en backtest, breakeven, trailing et sortie temporelle sont réévalués à chaque clôture M5 (pas à chaque tick comme en MT5). Le SL/TP posé via `strategy.exit` reste, lui, actif en intrabar.
- **Taille de position** : calculée par % d'équité avec `syminfo.pointvalue` ; vérifier que la quantité correspond bien aux unités du symbole choisi (once, lot, contrat CFD selon le broker du ticker).

## Limites connues

- Le déclenchement du breakeven utilise l'excursion haute/basse de la bougie clôturée : en intrabar, l'ordre réel de passage +1R puis retour n'est pas connu — le backtest peut être légèrement optimiste sur ce point.
- Le stop journalier porte sur le P&L **réalisé** du jour ; une position ouverte en forte perte flottante ne le déclenche pas.
- Le biais M15 (EMA50 + deux pivots fractals) peut rester `NEUTRE` longtemps en range et bloquer tous les trades — voulu, mais la fréquence de signaux est faible (souvent < 1 trade/jour).
- Le reset journalier suit le fuseau de la bourse du ticker (`time("D")`), qui peut différer de minuit heure serveur MT5 — les compteurs journaliers ne tomberont donc pas exactement au même moment que sur la version MT5.
- Stratégie de backtest/aide à la décision : TradingView ne passe pas d'ordres réels sans courtier connecté au panneau de trading.
