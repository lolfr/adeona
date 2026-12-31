# Architecture de Adeona

Adeona montre la qualité de toutes les connexions du Mac, fait passer un tunnel WireGuard par
celle qu'on choisit, l'en change sans couper les sessions, et dit où est la panne.

Ce document reprend la numérotation du cahier des charges d'origine (« CDC »), non publié, à
laquelle renvoient les commentaires du code (« CDC §7.4 », « F1 », « D3 »). Les commentaires citent
aussi des « cadrages » datés (« cadrage du 12/12, T1-T6 ») et une « consigne d'interface du 30/11 »
(dont les §4.x et §5.x ne sont pas ceux du CDC) : des notes de conception internes, non publiées,
dont le code et ses tests portent les règles. Les « défauts D1 à D7 du 08/12 » sont des anomalies
d'une revue, sans rapport avec les décisions D1 à D16. Il décrit le code **actuel** ; ce qui était
prévu et n'existe pas est marqué « non réalisé ».

## 3. Décisions fondatrices

| # | Décision | Conséquence |
| --- | --- | --- |
| D1 | Pas de bonding, pas d'agrégation de débit | Le hub est un point d'ancrage ; aucun ordonnanceur multipath |
| D2 | Tunnel WireGuard **embarqué** (WireGuardKit dans une extension NetworkExtension) | L'app choisit l'interface physique sous le tunnel ; fork léger de wireguard-go (§13) |
| D3 | **Split tunnel** | Seuls les préfixes désignés passent par le hub ; deux régimes de bascule (§7). Exception : le mode Voyage, allumé à la main (§7.4) |
| D4 | Swift natif | App de barre des menus + extension système ; distribution Developer ID |
| D5 | Un serveur hub WireGuard | Seul pair avec un port entrant ; héberge une sonde et, en option, un serveur de débit |
| D6 | Un second site de sonde, sans port entrant | **Suspendue** : deux sites (hub et maison) suffisent au verdict (§9) |
| D7 | Agent de sonde maison, un seul code, rôle par configuration | Hors de ce dépôt ; l'app ne fait que lire ses messages (§8.3) |
| D9 | Licence AGPL-3.0 | Les patches WireGuard restent sous MIT |
| D10 | Mesures distantes lues en **MQTT**, en lecture seule | Pas de lecture HTTP (§10) |
| D12 | **IPv4 par défaut** pour monter le tunnel, IPv6 en repli | Voir §6.5 ; le repli IPv6 est non réalisé |
| D13 | Plusieurs Macs possibles | Rien en dur : configuration WireGuard et profil de site par Mac |
| D14 | Interrupteur de routage dans le menu | §7.4 |
| D15 | Pilotage de la passerelle (coupure du WAN) | Non réalisé (voir F5) |
| D16 | Aucune alerte vers un service externe | Le menu, le journal et des notifications macOS locales seulement |

D8 et D11 concernaient l'installation d'origine et n'ont pas d'effet sur le code.

## 4. Topologie

Hub-and-spoke : le hub est le seul pair joignable depuis Internet ; le Mac et la maison montent
chacun un tunnel sortant vers lui. Le hub ne route entre pairs que les préfixes du split.

```
 Mac                                                  hub WireGuard (ex. 10.8.0.1)
 ┌──────────────────────┐ messages JSON ┌───────────┐  tunnel UDP   ┌──────────────┐
 │ app, barre des menus │◄─────────────►│ extension │══════════════►│ sonde, débit │
 │ décide, mesure, UI   │               │ système   │ épinglé sur   └──────▲───────┘
 └──────────┬───────────┘               └───────────┘ Ethernet, Wi-Fi,      │ tunnel
            │ MQTT en lecture (par le tunnel)          iPhone ou routeur    │ sortant
            ▼                                          mobile         ┌─────┴────────┐
   broker des sondes (facultatif) ◄───────────────────────────────────│ maison :     │
                                     extension ── preuve TLS ────────►│ serveur TLS  │
                                                                      └──────────────┘
```

Maison prouvée par TLS : ses préfixes quittent le tunnel et passent en direct (§7.4). Sondes
facultatives : l'app lit leurs mesures en MQTT, par le tunnel, en TLS mutuel (§8.3, §9).

## 5. Fonctions

| F | Fonction | État |
| --- | --- | --- |
| F1 | Monitoring : interfaces énumérées par SystemConfiguration, score 0–100 par interface, ligne Tunnel | Fait. Le score mesure le chemin vers le hub (3 échos ICMP par interface toutes les 30 s, médiane sur 10 min, latence et perte) ; pas de débit, pas de mode éco |
| F2 | Sondes liées à une interface sans toucher aux routes (`IP_BOUND_IF`, `requiredInterface`) | Fait |
| F3 | Bascule indolore, deux régimes (§7) | Fait |
| F4 | Statistiques locales (§10) | Fait ; l'historique des sites est lu en MQTT |
| F5 | Pilotage des équipements (passerelle, routeur mobile) par drivers à capacités | **Non réalisé** ; seule la lecture des sondes existe |
| F6 | Contrôles : test de débit | Fait : Cloudflare et caches Netflix (fast.com) par une interface donnée, serveur du hub par le tunnel. Bascules VPN natives et proxy : **non réalisés** ; iperf3 remplacé par un test HTTP vers le hub |
| F7 | Tunnel embarqué : configuration wg-quick, épinglage, surveillance, relance | Fait ; essai de plusieurs ports et repli IPv6 **non réalisés** (§6.5) |
| F8 | Localisation de panne (§9) | Fait |

## 6. Architecture du Mac

### 6.1 Cibles

| Cible | Contenu |
| --- | --- |
| `app/App` | Agent de barre des menus (`MenuBarExtra`), fenêtre (Aperçu, Connexions, Tunnel, Statistiques, Journal), Réglages, banc d'essai. Pilote l'extension par `NETunnelProviderManager`, l'active par `OSSystemExtensionRequest` |
| `app/Tunnel` | Extension **système** (`NEPacketTunnelProvider` + WireGuardKit patché), identifiant `<app>.tunnel` (celui de l'app vient de `ADEONA_BUNDLE_ID`). Elle survit à la fermeture de l'app |
| `app/Shared` | Messages app ↔ extension, coût du Wi-Fi (`NWPath.isExpensive`) |
| `AdeonaCore` | Package Swift : toute la logique testable, sans UI ni réseau (`swift test`) |

**Vérification de l'extension au lancement** : demande d'activation sans forcer (macOS ne remplace
que si le numéro de build diffère) ; l'extension renvoie son `CFBundleVersion`, un écart est
signalé. Réglages › Avancé : « Activer » (forcé) et « Désinstaller… ».

### 6.2 Modules de AdeonaCore

`Switch/` (bascule gardée `SwitchGuard`/`DirectSwitch`, surveillance `TunnelMonitor`, retour
`ReturnPolicy`/`ExpressReturn`, relais `RelayPolicy`, sondes Darwin), `Scoring/`, `Trust/`
(`HomeDetector`), `Tunnel/` (document wg-quick éditable sans perte, mode Voyage), `Site/` (profil),
`Stats/`, `Speedtest/`, `Verdict/` (verdict, sondes, historique), `Mqtt/` (codec 3.1.1, abonnement
seul), `UI/` (état dérivé, icônes, textes, événements, notifications, ordre de repli). Les vues ne
décident rien : l'icône, le menu et la fenêtre lisent un état unique, `UIState`,
calculé par une fonction pure. Le package partagé et les drivers prévus au CDC n'existent pas.

### 6.3 App ↔ extension

`NETunnelProviderSession.sendProviderMessage`, JSON versionné (`TunnelMessage.swift`) : `pin`,
`unpin`, `status`, `rebind`, `splitRoutes`, `routeMode`, `heartbeat`, `voyage`, `profile`, et
`probe` (banc). **Principe : l'extension exécute et rapporte, l'app décide.** Trois exceptions
assumées, qui tournent dans l'extension parce qu'elles doivent marcher app fermée :

1. la reconnaissance de la maison (`HomeWatcher`, §7.4) ;
2. le **relais de la surveillance** (`RelayWatcher`) : après 30 s sans battement de l'app (un
   toutes les 10 s), l'extension surveille avec la même logique : relance, puis repli si le mode
   est *Suivi*, jamais de retour. Au premier battement elle rend la main ; l'app relit ses faits ;
3. le mode Voyage, que l'extension suspend d'elle-même à la maison.

La configuration wg-quick et le profil de site sont remis à l'extension dans
`providerConfiguration` : dans son bac à sable, elle ne lit pas les fichiers de l'app.

### 6.4 Distribution

Developer ID, activation depuis `/Applications` seulement, pas de mise à jour automatique.

### 6.5 Montée du tunnel : double pile et ports

Mesuré : un partage iPhone sur réseau mobile IPv6 porte de l'IPv4 sur macOS (464XLAT), et
l'extension n'émet en IPv6 que si l'interface **principale** a une IPv6 routable. D'où D12 : un
endpoint IPv4 sert toutes les interfaces. L'extension monte vers l'endpoint de la configuration,
tel quel (une adresse en chiffres n'est pas résolue). **Non réalisés** : l'essai d'une liste de
ports UDP (redirigés côté hub) sur réseau filtré, et le repli IPv6.

### Profil de site

`~/Library/Application Support/Adeona/profile.conf`, au format wg-quick, hors du dépôt : ce qui
est propre à une installation. L'app le relit toutes les 3 s et le transmet à l'extension.

| Section | Clés | Allume |
| --- | --- | --- |
| `[Home]` | `Subnet`, `Broker`, `BrokerName`, `Route` (facultative) | reconnaissance de la maison, mesure « maison » du verdict |
| `[Hub]` | `Network`, `DNS`, `Speedtest`, `SpeedtestCeiling`, `HomeExitAddress` et `HomeExitDNS` (facultatives) | préfixes jamais retirés ; mode Voyage (si `DNS`) ; sortie Maison du mode Voyage (si `HomeExitAddress` : le Mac prend cette adresse dans le tunnel, le hub doit la router vers la maison) ; test de débit du tunnel |
| `[Probes]` | `Broker`, `ServerName`, `Identity`, `Topics`, `HomeSite` (défaut `home`) | lecture des sondes (étage 2 du verdict, historique) |

Une section absente ou invalide n'éteint que ce qui en dépend (ligne fautive dans Réglages ›
Profil). Sans profil : connexions, bascules et débits Internet fonctionnent.

## 7. Bascule : deux régimes

| | Régime tunnel | Régime direct |
| --- | --- | --- |
| Trafic | préfixes du split | tout le reste |
| Mécanisme | `pin` : l'extension pose `IP_BOUND_IF` sur ses sockets UDP | ordre des services (`SCPreferences`, droit `system.preferences.network`) |
| Sessions | survivent (même pair, même adresse de tunnel) | les **nouvelles** connexions changent de lien ; les ouvertes restent sur l'ancien tant qu'il est branché |

Un clic sur une interface déplace le tunnel ; le trafic direct a sa ligne « Changer… » et un
confirmateur, et ne bascule jamais seul.

### 7.1 Séquence commune (`SwitchGuard`, `DirectSwitch`)

1. **Pré-vol** par l'interface visée. Tunnel : contrôle de route (socket UDP liée, `connect()`
   vers l'endpoint), puis 3 échos ICMP vers le hub ; refus si tous sont perdus. Direct :
   résolution DNS + TCP vers des cibles publiques. Sur un clic, un refus « sans réponse » est
   retenté une fois (interface tout juste branchée).
2. **Bascule** : le tunnel d'abord, l'ordre des services ensuite s'il est demandé.
3. **Vérification**. Tunnel : un écho revient par le tunnel sous 2 s (un toutes les 200 ms) **et**
   des octets sont sortis par l'interface visée (`ifi_obytes`) ; le handshake WireGuard ne se
   renouvelle pas à l'épinglage et ne peut servir de critère. Direct : sous 20 s, l'interface
   principale est la cible et une cible publique répond.
4. **Commit ou retour arrière** vers l'interface et l'ordre précédents.
5. **Journal** : événement typé, horodaté UTC.

Étapes nommées dans le menu. Une bascule ratée coûte environ 2,5 s de trafic, session SSH gardée.

### 7.2 Modes et surveillance continue

Trois modes (`MonitorMode`, affichés *Manuel*, *Automatique*, *Fixe*) : *Manuel* (`manual`),
*Suivi* (`follow` : repli et retour automatiques), *Verrouillé* (`locked`). Hors
*Suivi*, une panne est relancée sur place et signalée, sans changer d'interface.

**Surveillance** (`TunnelMonitor`) : un écho par le tunnel vers le hub toutes les 2 s ; 3 échecs
d'affilée = panne (6 s). Paliers : relance sur un **nouveau port local** (`rebind`, patch 0008,
contre une traduction d'adresse coincée), puis en *Suivi* bascule gardée selon l'**ordre de
repli**, sinon « dégradé » (sonde espacée jusqu'à 60 s, repli retenté). Interface porteuse
disparue : relance sautée, repli immédiat. Un écho perdu après un changement de routes est excusé 3 s.

**Ordre de repli** (`FallbackOrder`), réglable : Ethernet › Wi-Fi › iPhone › Routeur mobile. Un
filaire dans un réseau déclaré mobile est un « routeur mobile » ; un Wi-Fi coûteux pour macOS, un
« iPhone ».

**Retour** (`ReturnPolicy`), en *Suivi* : le tunnel revient vers une interface mieux classée
redevenue fiable (3 tours de score sans perte, 90 s). Anti-rebond : une panne dans les 5 min après
un retour double l'exigence (plafond 18 tours) ; un clic manuel suspend le retour jusqu'à la
prochaine panne. Jamais de retour vers un Wi-Fi dont le portail captif n'est pas passé ; un retour
raté que ce portail explique n'est pas compté. **Retour express** (`ExpressReturn`) : tunnel au forfait et interface gratuite
mieux classée qui apparaît, les 3 tours sont faits à 5 s d'intervalle (retour en 6 à 15 s).
Le suivi au score avec hystérésis (écart de 15 points pendant 60 s) est **non réalisé**.

### 7.4 Interrupteur de routage et reconnaissance de la maison

On coupe **la route, pas le tunnel** : « hors hub » retire à chaud les préfixes du split des
réglages réseau de l'extension (`setTunnelNetworkSettings`, sans toucher à wireguard-go). Le
réseau du hub (`[Hub] Network`) reste toujours annoncé. Interrupteur à trois états, mémorisé :
*Automatique* (défaut), *Toujours par le hub*, *Jamais par le hub*.

En automatique, l'extension reconnaît la maison (`HomeWatcher` + `HomeDetector`, pur et testé),
sans SSID (il exigerait la localisation) : une interface physique porte une adresse de
`[Home] Subnet`, **et** une connexion TLS par cette interface vers `[Home] Broker` présente en
moins de 2 s un certificat valide pour `[Home] BrokerName` (nom et chaîne, sans épingler de clé).
L'adresse MAC de la passerelle n'est pas lue (écart assumé).

Anti-rebond asymétrique : couper la route exige une preuve puis 5 s de stabilité ; le moindre
doute (interface disparue, preuve échouée au contrôle toutes les 60 s ou à chaque changement de
chemin) la rétablit aussitôt. Seule tolérance : un dépassement de délai isolé est retenté une
fois. Maison reconnue, le tunnel annonce une **route de couverture** (`[Home] Route`), moins
précise que celle du réseau local : si l'interface disparaît, le noyau renvoie le trafic de la
maison dans le tunnel sans attendre l'extension.

**Mode Voyage** (`Voyage.swift`), exception assumée à D3, allumé à la main : tout passe par le
hub, DNS compris (`[Hub] DNS`, joint par le tunnel). Routes annoncées = complément des plages
locales et privées en IPv4, `2000::/3` en IPv6 (pour ne pas capter le préfixe NAT64 du CLAT).
L'app vérifie d'abord que le portail captif est passé. Non vérifié : un préfixe NAT64 situé dans
`2000::/3` ferait boucler le tunnel.

### 7.5 Résultats mesurés, en résumé

Sur trois interfaces et trois opérateurs, dix cycles aller-retour : 20 bascules sur 20 réussies,
perte maximale 0,2 à 0,5 s, session SSH intacte, délai de bascule sous 300 ms. Interface absente :
refus au pré-vol en 18 ms. Trou noir simulé : relance sur un nouveau port efficace en 250 ms ;
trou noir sur toute l'adresse : repli gardé rétabli en 11 s, session intacte. Wi-Fi coupé en
*Suivi* : repli en 0,1 à 2,2 s. Retrait ou annonce des routes du split : 67 à 231 ms, sans perte.

## 8.3 Sujets MQTT des sondes

L'agent de sonde n'est pas dans ce dépôt. L'app lit, sous le préfixe `[Probes] Topics` :

```
<préfixe>/<site>/measure/<cible>              retenu · {ts, target, rtt_ms:[…], loss, tcp_ms, …}
<préfixe>/history/<site>/<cible>/<période>    retenu · résumé et série (1h, 24h, 7d, 30d)
```

Une mesure est datée par son `ts`, jamais par sa réception (un message retenu peut être vieux) ;
au-delà de 2 min, la sonde est muette. Le verdict lit la sonde du hub (cible `<site>-tunnel` : la
maison par le tunnel ; et la maison par un autre chemin), où `<site>` est le site de la maison,
`[Probes] HomeSite`. Le client (`ProbeChannel`, `MqttCodec`)
ne publie rien ; identité dans le Trousseau, broker vérifié contre `sondes-ca.pem`.

## 9. Localisation de panne (F8)

Le verdict (`Verdict.swift`) est une fonction pure des dernières mesures, qui **informe** sans
jamais déclencher de bascule. Sept valeurs : *Mac*, *hub*, *tunnel*, *tunnel de la maison*,
*maison*, *cible*, *indéterminé*. Deux étages :
1. **Mac seul** (`VerdictWatcher`, à chaque tour de 30 s) : une cible publique par l'interface
   porteuse, le hub par cette interface, le hub par le tunnel, le service de la maison en TCP ;
2. **sondes**, quand elles sont lisibles et fraîches : elles départagent « maison » et « tunnel de
   la maison ». Sans elles, ce cas reste *indéterminé*.

### 9.1 Règles

« ko » au-delà de 50 % de perte (`VerdictThresholds.lossKo`). La table à trois sites du CDC (et
la valeur *chemin*) a été remplacée par une table à deux sites ; la règle du RTT (5 × la médiane
sur 30 jours) est **non réalisée**. Une panne s'annonce quand deux tours de suite la placent au
même endroit ; le retour à la normale, tout de suite (`VerdictTracker`). Le texte n'apparaît
dans l'Aperçu et le menu que si quelque chose ne va pas.

### 9.2 Ce que le verdict ne fait pas

Aucune bascule, aucun traceroute ; une panne chez un tiers donne *cible*.

### 9.3 Tests

Chaque ligne de la table est un test sur une matrice synthétique (`VerdictTests`).

## 10. Statistiques

`stats.sqlite` (SQLite du système, dossier de l'app) : à chaque tour de 30 s, une ligne par
interface, suivie par le **nom de son service réseau** (échos, RTT, score), une pour le tunnel ;
agrégats horaires ; tests de débit. Rétention : 48 h, 90 j pour les heures, un an pour débits et
événements (`events.jsonl`). Page Statistiques : frise « qui a porté le tunnel », RTT, table par
interface, historique des sites. App fermée ou Mac en veille : un **trou**, jamais un zéro.

### 10.1 Honnêteté des métriques

Un débit n'existe que mesuré par un test actif (Internet public ou chemin du tunnel) ; sinon vide.

### 10.2 Conventions

Horodatage UTC partout (ISO 8601 à l'export CSV), affichage en heure locale.

## Notifications

`Notices` (pur) et `Notifier`, une notification par sujet, la suivante remplaçant la précédente :
**connexion** (repli au forfait, urgente, puis retour ; « Revenir maintenant »), **relais**
(verdict *hub*), **tunnel** (dégradé depuis plus de 10 s). Anti-bruit de 5 min ; rien app fermée.

## 12. Sécurité

### 12.1 Secrets

La clé privée WireGuard du Mac fait partie de la configuration wg-quick, enregistrée dans les
préférences VPN du système (`providerConfiguration`) et remise ainsi à l'extension ; le cahier des
charges prévoyait le Trousseau, ce n'est pas réalisé. L'identité client des sondes est dans le
Trousseau de session, clé non extractible. Le dépôt ne contient aucun secret : le profil de site et
`Developer.xcconfig` vivent hors de lui.

### 12.3 Ce que le tunnel ne doit pas devenir

Pas de sortie Internet par défaut : l'extension refuse un `AllowedIPs` en `/0` (seule exception,
le mode Voyage). Le hub déchiffre le trafic entre pairs : il est **de confiance**, chaque côté
filtre ce qu'il laisse passer.

## 13. Spike : l'épinglage

Hypothèse fondatrice, vérifiée : un tunnel WireGuard embarqué s'épingle sur une interface et se
ré-épingle à chaud sans perdre la session (WireGuardKit seul suit la route par défaut). Le banc
reste dans l'app (fenêtre « Banc d'essai ») et dans `spike/`.

### 13.2 Le patch

`IP_BOUND_IF` / `IPV6_BOUND_IF` sur les sockets UDP de wireguard-go, modifiable à chaud
(`wgSetBoundInterface`), plus `wgRebind` (nouveau port local). Détail, API et procédure de rebase :
[`wireguard-patch.md`](wireguard-patch.md).

### 13.3 Protocole de test

Tunnel avec un seul pair (le hub, `AllowedIPs` réduit à lui), deux ou trois interfaces actives,
session SSH et ping dans le tunnel ; épingler A, 30 s, B, 30 s, dix cycles ; débrancher
l'interface épinglée. Critères : session intacte, perte ≤ 2 s, délai < 500 ms (`SwitchProtocolRunner`).

## 14. Limites connues

1. **Fork de wireguard-go** : une dette ; rebase des patches à chaque mise à jour.
2. **Bascule directe** : seules les nouvelles connexions changent de lien (aucune API ne déplace
   une connexion TCP).
3. **iPhone** : pas d'API pour le partage ; en USB-C, décocher « Désactiver sauf si nécessaire ».
4. **Débits** : uniquement par tests actifs.
5. **Latence du hub** : détour vers la maison ; l'interrupteur §7.4 l'évite à la maison.
7. **IPv6** : l'extension ne peut émettre en IPv6 que si l'interface principale en a (§6.5).
10. **Extension système** : elle survit à la suppression de l'app ; « Désinstaller… » dans Réglages.
11. **Trou noir du lien mobile** : plus rien ne passe, sans erreur locale ; seule la sonde le voit.
13. **Réseau qui filtre le ping** : interface jamais jugée fiable, pas de retour automatique.
14. **Lien mobile en Ethernet** : reconnu au sous-réseau ; un filaire tiers dans la plage passe
    après le Wi-Fi.

Numéros manquants (6, 8, 9, 12) : passerelle, multi-Mac, licence, publication (D15, D13, D9).
