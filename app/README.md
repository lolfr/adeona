# Adeona — l'app

Agent de barre des menus et son extension tunnel. Sortis de `spike/` le 30/11/2026 ; `spike/` garde
le banc de mesure (scripts, patches WireGuard, `vendor/`, résultats). L'identifiant de
l'app vient de `Config/Developer.xcconfig` (`ADEONA_BUNDLE_ID`), celui de l'extension en
dérive (`<identifiant>.tunnel`).

Architecture : [`docs/architecture.md`](../docs/architecture.md).

| Dossier | Contenu |
|---|---|
| `App/` | modèle (`AppModel`), liaison au moteur (`TunnelController`, `GuardedSwitch`, `TunnelSurveillance`, `InterfaceLister`), banc d'essai (`BenchView`) |
| `App/UI/` | `Theme.swift` (charte), `MenuBarIcon.swift`, `MenuView.swift`, `MainWindow.swift` |
| `Tunnel/` | extension système : WireGuard épinglé, routes du split, reconnaissance de la maison |
| `Shared/` | messages app ↔ extension |
| `Config/` | `Shared.xcconfig` (version), `Developer.xcconfig` (équipe de signature, hors dépôt) |

La logique qui se teste vit dans `../AdeonaCore` : bascule gardée, surveillance, reconnaissance
de la maison, **état dérivé de l'interface (`UIState`) et géométrie de l'icône** (`swift test`).

## Construire et installer

Voir le [README racine](../README.md) : prérequis (Xcode, `xcodegen`, `go`), reconstruction des
forks WireGuard, génération du projet, installation dans `/Applications`, et la règle du numéro
de build de l'extension.

## Où en est l'interface (étapes de la consigne, §8)

- [x] **1. Socle et icône « Barres »** : trois scènes, charte, `UIState`, `IconState`, ajouts moteur du §3.
- [x] **2. Menu** : interrupteur, routes par le hub, bascule par clic avec étapes nommées, mode, ligne d'état.
- [x] **3. Réglages** : formulaire du tunnel sans perte (import de fichier, éditeur de texte), maison, surveillance, bascule, barre des menus, diagnostic.
- [x] **4. Aperçu et Journal** : état en direct et commandes dans la fenêtre, événements typés conservés, export CSV.
- [x] **5. Styles « Voies » et « Glyphes »** : les trois styles dessinent le même état, géométrie testée.
- [x] **6. Trafic direct** : ligne « Changer… » et confirmateur ; bascule gardée dans AdeonaCore (pré-vol, ordre des services, vérification, retour arrière).
- [ ] 7. Statistiques (attend la conservation longue des mesures, F4)
