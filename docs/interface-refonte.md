# Interface — refonte du 12/12/2026

Objectif : une interface lisible par quelqu'un qui ne connaît ni WireGuard ni le RTT, dans
l'apparence standard de macOS, en vue d'une publication du dépôt. Maquette de référence :
canevas « Adeona — refonte de l'interface » (9 écrans).

## Principes

1. **Apparence macOS** : SF Pro, couleurs sémantiques d'AppKit, mode clair et sombre, couleur
   d'accent de l'utilisateur. Le monospace ne sert qu'aux valeurs techniques (`Theme.mono`).
2. **Une phrase d'abord** : chaque page commence par un état en français courant ; les chiffres
   viennent ensuite, commentés (« 12 ms — idéal pour la visio »).
3. **Les détails bruts sont dans un onglet** « Détails techniques » (Connexions, Tunnel), jamais
   sur la première vue.
4. **La forme ou le mot portent l'état**, la couleur vient en second (§7, inchangé) : jauge à
   barres + mot pour la qualité, symboles ✓ ✕ ? pour la chaîne de la panne.
5. **Les vues ne décident rien** : tous les textes nouveaux sont dans
   `AdeonaCore/UI/PlainText.swift`, testés (`PlainTextTests`). `MenuText`, `VerdictText` et le
   journal gardent le vocabulaire du moteur.

## Structure

| Où | Contenu |
| --- | --- |
| Barre latérale | Aperçu · Connexions · Tunnel · Statistiques · Journal, et l'état en pied |
| Aperçu | État en une phrase, chaîne de la panne (si panne), 3 tuiles, connexions, « En cas de panne », activité |
| Connexions | Liste à gauche ; fiche à onglets Résumé · Historique · Détails techniques |
| Tunnel | Onglets État · Routage · Détails techniques |
| Statistiques | Onglets Disponibilité · Réactivité · Débit · Sites ; période dans un menu |
| Journal | Filtres en onglets, recherche, export CSV |
| Réglages (⌘,) | Scène `Settings`, onglets Général · Tunnel · Maison · Surveillance · Barre des menus · Avancé |
| Menu | En-tête d'état, tunnel et Voyage, connexion cochée, « En cas de panne », commandes ⌘O ⌘, ⌘Q |

## Lexique

| Moteur, journal | Interface |
| --- | --- |
| hub | relais |
| score 0–100 | qualité : Excellente (≥ 90) · Bonne (70–89) · Moyenne (50–69) · Faible (1–49) · Sans réponse (0) |
| RTT | temps de réponse, réactivité |
| porteuse, porte le tunnel | connexion utilisée |
| bascule | changement de connexion |
| Suivi · Manuel · Verrouillé | Automatique · Manuel · Fixe |
| routes par le hub | accès à la maison, « passer par le relais » |
| split, préfixes | réseaux joints par le tunnel |
| pré-vol, épinglage | vérification, changement |

## Construire

Trois fichiers nouveaux dans `app/App/UI` (`Components.swift`, `ConnectionsView.swift`,
`TunnelView.swift`) : relancer `xcodegen generate` avant d'ouvrir le projet.
