<p align="center"><img src="docs/icon/icon.png" width="160" alt=""></p>

# Adeona

> Garde le tunnel du Mac sur la meilleure connexion, et le ramène à la maison.

*[English](README.md) · Français*

Une app de barre des menus pour macOS qui montre d'un coup d'œil la qualité de toutes les
connexions du Mac (Ethernet, Wi-Fi, iPhone, routeur mobile) et fait passer le trafic par un tunnel
WireGuard **épinglé sur la connexion choisie**. Quand elle faiblit, le tunnel bascule sur une autre
sans couper les sessions en cours ; quand la connexion habituelle revient, il y retourne.

Adeona est la déesse romaine qui ramène les voyageurs sains et saufs chez eux. L'app s'appelait
NetHealth jusqu'en décembre 2026.

État : **en usage quotidien** sur macOS. Architecture : [`docs/architecture.md`](docs/architecture.md).
L'interface parle français et anglais : elle suit la langue de macOS, ou celle choisie pour Adeona
dans Réglages Système › Général › Langue et région › Applications.

## Ce qu'elle fait

- **Tunnel WireGuard embarqué** (extension système), épinglé sur une interface et ré-épinglé à
  chaud : une bascule prend moins d'une seconde, la session SSH ou visio continue.
- **Bascule automatique** selon un ordre de secours réglable (par défaut Ethernet › Wi-Fi ›
  iPhone › routeur mobile), avec vérification et retour arrière si le trafic ne passe pas.
- **Retour rapide** : quand une connexion non coûteuse réapparaît alors que le tunnel est au
  forfait, trois mesures rapprochées suffisent ; retour en 6 à 15 s au lieu d'1 à 2 min. Le partage
  de connexion d'un iPhone, que macOS dit coûteux, n'est jamais pris pour un Wi-Fi ordinaire.
- **Notifications** : repli sur une connexion au forfait (urgente, elle passe les modes
  Concentration), retour, relais injoignable, tunnel en panne (seulement après 10 s, pour ne
  pas alerter sur un simple changement de réseau).
- **Maison reconnue** : chez soi, prouvé par un certificat et pas seulement par l'adresse, le
  trafic local passe en direct plutôt que par le hub. Son nom affiché se règle (« Maison » par défaut).
- **Mode Voyage** : le DNS passe aussi par le hub sur un réseau qu'on ne contrôle pas.
- Mesures de débit, statistiques, journal des événements, trois styles d'icône.

## Ce qu'il faut

- un Mac sous macOS 15 ou plus, Xcode 27.2 ou plus ;
- un **compte développeur Apple** : une extension système doit être signée ;
- un **hub WireGuard à soi** (un serveur joignable depuis Internet) et son fichier de configuration
  pour le Mac ;
- facultatif : un serveur à la maison pour la preuve « je suis chez moi » (TLS), et des sondes
  réseau qui publient leurs mesures en MQTT.

## Construire

Deux outils de Homebrew sont nécessaires.

```sh
brew install xcodegen go                 # go : compile la partie WireGuard (wireguard-go)
spike/scripts/bootstrap-vendor.sh        # forks WireGuard patchés → spike/vendor (non versionné)
cp app/Config/Developer.xcconfig.template app/Config/Developer.xcconfig
#   puis y renseigner ADEONA_TEAM (votre team id) et ADEONA_BUNDLE_ID (identifiant de l'app)
cd app && xcodegen generate              # produit Adeona.xcodeproj (non versionné)
open Adeona.xcodeproj                 # schéma Adeona, Mon Mac
```

L'identifiant de l'app (`ADEONA_BUNDLE_ID`, dans un domaine à vous) donne aussi celui de
l'extension (`<identifiant>.tunnel`). Ne le changez plus une fois l'app installée : pour macOS, un
autre identifiant est une autre app. Sans `Developer.xcconfig`, l'app se construit avec
`org.example.adeona` et sans équipe, pour les tests et la compilation.

Les forks sont reconstruits à partir des dépôts officiels de WireGuard, aux versions figées dans
`spike/vendor.lock`, puis les patches de `spike/patches/` y sont appliqués
(voir [`docs/wireguard-patch.md`](docs/wireguard-patch.md)).

Tests de la logique (bascule, surveillance, profil, textes de l'interface) :

```sh
cd AdeonaCore && swift test
```

Avec Xcode 26, `swift test` copie le catalogue de textes sans le compiler : les deux tests en
anglais sont alors sautés ; `xcodebuild test -scheme AdeonaCore -destination platform=macOS`
(celui de la CI) les lance tous.

## Installer

Une extension système ne s'active que depuis `/Applications`. Compiler d'abord (⌘B dans Xcode :
`xcodegen` ne fait que générer le projet), quitter l'app en cours, puis supprimer l'ancienne
copie : `ditto` fusionne les dossiers et laisserait traîner d'anciens fichiers dans l'app.

```sh
osascript -e 'quit app "Adeona"'
rm -rf /Applications/Adeona.app
ditto "$(ls -td ~/Library/Developer/Xcode/DerivedData/Adeona-*/Build/Products/Debug/Adeona.app | head -1)" /Applications/Adeona.app
open /Applications/Adeona.app
```

`ls -td … | head -1` prend le build le plus récent, au cas où Xcode en garde plusieurs (un par
copie du projet). Sans `quit`, `open` ne fait que ramener l'ancienne instance au premier plan.

Au lancement, l'app active elle-même son extension ; la première fois, macOS demande de
l'autoriser dans Réglages Système › Général › Ouverture et extensions (l'app le rappelle dans son
menu). La configuration du tunnel (un fichier WireGuard vers votre hub) s'importe dans
Réglages › Tunnel.

⚠️ **macOS ne remplace l'extension que si son numéro de build change.** Toute modification de
`app/Tunnel/`, de `app/Shared/` ou de ce que l'extension utilise impose d'augmenter
`CURRENT_PROJECT_VERSION` dans `app/Config/Shared.xcconfig`. Au lancement suivant, l'app voit
l'écart et remplace l'extension d'elle-même ; à version égale, elle la garde sans couper le tunnel.

## Le profil de site

Ce qui est propre à une installation (le réseau de la maison, le hub, les sondes) vit dans un seul
fichier, hors du dépôt : `~/Library/Application Support/Adeona/profile.conf`, au format des
fichiers WireGuard.

```ini
[Home]
Subnet = 192.0.2.0/24            # le réseau de la maison
Broker = 192.0.2.10:8883         # le serveur qui prouve qu'on est chez soi…
BrokerName = home.example.org    # …et le nom attendu sur son certificat

[Hub]
Network = 198.51.100.0/24        # le réseau du hub WireGuard
DNS = 198.51.100.1               # facultatif : sans lui, pas de mode Voyage

[Probes]                         # facultatif : sondes réseau externes
Broker = 192.0.2.10:8884
ServerName = 192.0.2.10
Identity = adeona-mac
Topics = probes
HomeSite = home                  # le site de la maison dans les sujets des sondes (défaut : home)
```

Réglages › Profil montre l'état de chaque section et crée le fichier à partir d'un exemple
entièrement commenté. Une section absente éteint seulement ce qui en dépend ; sans aucun profil,
connexions, bascules et débits Internet fonctionnent. L'app relit le fichier toute seule, tunnel
compris.

## Empreinte

Mesurée sur un MacBook à puce Apple, tunnel actif, toutes fenêtres fermées (build Debug) : l'app
consomme environ **1 % d'un cœur** et **50 Mo**, l'extension environ 1 % et 12 Mo. Fenêtres
fermées, l'interface ne se redessine pas : le temps restant va aux mesures.

## Arborescence

| Dossier | Contenu |
| --- | --- |
| `app/` | l'app de barre des menus et son extension tunnel (voir [`app/README.md`](app/README.md)) |
| `AdeonaCore/` | la logique testée : bascule gardée, surveillance, profil, état de l'interface, textes |
| `docs/` | architecture, patch WireGuard, notes sur l'interface |
| `spike/` | banc de mesure d'origine : scripts, patches WireGuard, `vendor.lock`, exemple de hub |
| `.githooks/` | garde-fou facultatif avant un push (voir plus bas) |

L'icône de l'app est un document Icon Composer, `app/App/AppIcon.icon`, dessiné par l'auteur : une
maison, et dessous un chemin qui se sépare. Pour la changer, remplacer ce dossier et recompiler ;
Xcode en tire aussi l'icône des macOS d'avant 26. `docs/icon/icon.png`, affiché en tête de cette
page, en est un rendu (`ictool`, livré avec l'Icon Composer de Xcode).

## Avant de pousser : le garde-fou

`.githooks/pre-push` refuse un push dont l'arbre contient un mot d'une liste personnelle (adresses,
noms de machines, domaine…). La liste vit **hors du dépôt**, dans `~/.config/adeona/interdits`
(un motif par ligne, `#` pour un commentaire) : la versionner publierait ce qu'elle protège. Sans
liste, le crochet ne fait rien.

```sh
git config core.hooksPath .githooks
```

Licence : AGPL-3.0-or-later. Les patches sur wireguard-go et wireguard-apple restent sous licence
MIT, comme leurs projets d'origine.
