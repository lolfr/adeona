# Patch wireguard-go / wireguard-apple : épinglage d'interface

Référence CDC : D2, §13.2, limite 14.1. Ce document est la dette assumée : il décrit
le patch, son API, ses limites et la procédure de rebase à chaque mise à jour de
WireGuardKit.

## Pourquoi

`WireGuardAdapter` (wireguard-apple) observe `NWPathMonitor` et relance ses sockets
quand la route par défaut change (`wgBumpSockets` → `device.BindUpdate()`). C'est du
roaming subi : l'interface sous le tunnel est toujours celle de la route par défaut.
Rien n'expose un choix d'interface, ni dans WireGuardKit, ni dans wireguard-go
(`conn.StdNetBind`).

Adeona veut l'inverse : l'app choisit l'interface physique qui porte le tunnel et
peut en changer à chaud sans couper les sessions qui passent dedans (F3, §7).

## Ce que fait le patch

### wireguard-go (`conn/`)

| Fichier | Changement |
| --- | --- |
| `bind_std.go` | Champ `boundIfIndex int` sur `StdNetBind` ; `Open()` ré-applique le pin sur les sockets fraîchement créés (échec = `Open` échoue) ; `Close()` factorisé en `closeLocked()` qui **conserve** l'index. |
| `boundif_darwin.go` (nouveau) | `SetBoundInterface(ifIndex)`, `BoundInterface()`, `IsOpen()`, `applyBoundInterfaceLocked()` : pose `IP_BOUND_IF` sur le socket v4 et `IPV6_BOUND_IF` sur le socket v6 via `SyscallConn().Control`. |
| `boundif_default.go` (nouveau) | Stubs `!darwin` : `SetBoundInterface` renvoie `ErrBoundInterfaceUnsupported`, le reste est neutre. |
| `boundif_darwin_test.go` (nouveau) | Pin à chaud, persistance à travers Close/Open, dépinglage, refus d'un index inexistant, conservation du pin précédent après refus. |

Propriétés :

- **À chaud.** Sur Darwin, `IP_BOUND_IF` se change sur un socket déjà lié ; le noyau
  jette la route en cache (`inp_bindif`), le prochain `sendmsg` sort par la nouvelle
  interface avec une adresse source prise dessus, et seuls les datagrammes arrivant par
  elle sont acceptés. Pas de recréation de socket, donc pas de perte de port local.
- **Persistant.** L'index survit à `Close()` et est ré-appliqué par `Open()` : un
  `BindUpdate` déclenché par `NWPathMonitor` garde le pin.
- **Transactionnel.** Si le noyau refuse le nouvel index (ENXIO : interface inexistante),
  l'index précédent est conservé et ré-appliqué sur les sockets. Un refus ne casse jamais
  un pin en place et ne fait pas échouer les `Open` suivants.
- **Volontairement sans roaming silencieux.** Si l'interface épinglée disparaît, les
  envois échouent, `Open()` échoue après le `BindUpdate` du changement de chemin, le
  tunnel tombe. C'est le comportement attendu par §13.3 : c'est l'app qui ré-épingle.

### wireguard-apple

| Fichier | Changement |
| --- | --- |
| `Sources/WireGuardKitGo/api-apple.go` | `wgSetBoundInterface(handle, ifIndex)` : applique le pin via `StdNetBind.SetBoundInterface` ; si les sockets sont fermés (interface disparue puis `BindUpdate` abandonné), les recrée avec le nouveau pin, et restaure le pin précédent si cette recréation échoue ; **depuis l'état non épinglé (index 0), recrée toujours les sockets** (patch 0006 : dans la Network Extension, l'option posée à chaud sur une socket jamais épinglée est acceptée mais ne déplace pas le trafic, mesuré le 30/11) et revient à l'état non épinglé si la recréation échoue ; envoie ensuite un keepalive pour que le pair apprenne la nouvelle adresse source sans attendre le prochain paquet de données. `wgGetBoundInterface(handle)` lit l'index courant. Codes de retour : 0 ok, -1 handle inconnu, -2 bind non standard, -3 pin refusé (précédent conservé). |
| `Sources/WireGuardKitGo/wireguard.h` | Déclarations C de `wgSetBoundInterface`, `wgGetBoundInterface` et `wgRebind` (patch 0008). |
| `Sources/WireGuardKitGo/go.mod` | wireguard-go remonté au commit épinglé dans `spike/vendor.lock` et `replace` vers le fork local. |
| `Sources/WireGuardKitGo/Makefile` | Le diff du runtime Go (`mach_continuous_time`) ne fait plus échouer le build s'il ne s'applique pas ; il s'applique sur Go 1.27.4. **Patch 0007** : la bibliothèque `libwg-go-<arch>.a` dépend aussi des sources Go du pont et du fork `wireguard-go` (hors tests) et de `go.sum`. En amont, elle ne dépendait que de `go.mod` : modifier `api-apple.go` ou le fork ne recompilait rien et l'extension gardait l'ancien code sans le signaler (vécu le 30/11 avec le patch 0006). |
| `Sources/WireGuardKit/WireGuardAdapter.swift` | `setBoundInterface(index:completionHandler:)`, `getBoundInterface(completionHandler:)`, erreur `.setBoundInterface(Int32)` ; l'index est mémorisé dans l'adaptateur et ré-appliqué à chaque démarrage du backend (un pin demandé avant `start` vaut dès le premier handshake) ; `backendVersion` rendu public. **Patch 0008** : `rebind(completionHandler:)` et erreur `.rebind(Int32)`. |
| `Sources/WireGuardKitGo/api-apple.go` (patch 0008) | `wgRebind(handle)` : recrée les sockets UDP sur un **nouveau port local aléatoire** (`listen_port=0` par l'UAPI, puis `BindUpdate`), en gardant l'épinglage, puis envoie un keepalive. Un `BindUpdate` seul rouvre sur le même port, ce qui ne débloque pas une traduction d'adresse coincée chez l'opérateur : le 30/11, le lien mobile a mis le tunnel en trou noir 6 min sans erreur locale, et le trafic n'est revenu que par un nouveau port externe. Sert à la surveillance continue de l'app (CDC §7.2). Codes : 0 ok, -1 handle inconnu, -2 échec. |
| `Package.swift` | `swift-tools-version` 5.3 → 5.5 : les plateformes `.macOS(.v12)` / `.iOS(.v15)` n'existent pas en 5.3 et la résolution échoue sous Xcode 27. |

### Ce que le patch ne fait pas

- Pas de choix de famille d'adresse (D12, §6.5) : le pin vaut pour les deux sockets ;
  c'est l'endpoint (A ou AAAA) qui décide de la famille utilisée. La logique « IPv6 si
  l'interface n'a pas d'IPv4 routable » est côté app, hors spike.
- Pas d'essai multi-ports (§6.5) : hors spike.
- Pas de source sticky (`sticky_linux.go`) : sans objet sur Darwin.

## Pourquoi un keepalive après le pin

Après le pin, les paquets sortent par la nouvelle interface, donc avec une nouvelle
adresse source publique. WireGuard gère ce roaming nativement : le pair met à jour
l'endpoint dès qu'il reçoit un paquet authentifié depuis la nouvelle adresse. Sans
keepalive, cette mise à jour attend le prochain paquet de données ; avec, elle est
immédiate. C'est ce qui vise la perte ≤ 2 s et le délai < 500 ms de §13.3.

## Dépôt et versions

Les forks ne sont pas versionnés dans ce repo. `spike/vendor/` est reconstruit par
`spike/scripts/bootstrap-vendor.sh` :

1. clone des deux dépôts amont aux commits épinglés dans `spike/vendor.lock` ;
2. branche `nethealth-boundif` ;
3. `git am` des patches de `spike/patches/<projet>/`.

Les patches sont la source de vérité. Pour les régénérer après une modification des
forks :

```sh
cd spike
git -C vendor/wireguard-go format-patch <sha-amont>..HEAD -o "$PWD/patches/wireguard-go"
git -C vendor/wireguard-apple format-patch <sha-amont>..HEAD -o "$PWD/patches/wireguard-apple"
```

## Rebase sur une nouvelle version amont

À chaque mise à jour de WireGuardKit ou de wireguard-go :

1. Mettre à jour les SHA dans `spike/vendor.lock`.
2. `rm -rf spike/vendor && spike/scripts/bootstrap-vendor.sh` : `git am` échoue sur les
   conflits ; les résoudre dans `spike/vendor/<projet>`, `git am --continue`.
3. Points de friction attendus :
   - `conn/bind_std.go` : la structure de `StdNetBind` et la fin de `Open()` bougent
     parfois (batching, offload). Le patch n'y touche qu'à trois endroits.
   - `api-apple.go` : la signature de `wgBumpSockets` sert de modèle ; rester aligné.
   - `WireGuardAdapter.swift` : la machine à états `State` ; le pin se ré-applique dans
     `startWireGuardBackend`.
   - `go.mod` de WireGuardKitGo : remonter la version de wireguard-go dans `require` et
     garder le `replace`.
4. Vérifier :
   ```sh
   (cd spike/vendor/wireguard-go && go build ./... && go test ./conn/)
   (cd spike/vendor/wireguard-apple/Sources/WireGuardKitGo && go vet . && ARCHS=arm64 make build && make clean)
   ```
5. Régénérer les patches (ci-dessus) et committer `vendor.lock` + `patches/`.

## Build

- Go ≥ 1.23 (`brew install go` ; testé avec 1.27.4). Le Makefile copie le GOROOT dans
  `.tmp/` et lui applique `goruntime-boottime-over-monotonic.diff`.
- Xcode compile le pont via la cible externe `WireGuardGoBridgemacOS` (`make`), qui
  dépose `libwg-go.a` dans `BUILT_PRODUCTS_DIR` ; le module `WireGuardKitGo` du package
  y ajoute `-lwg-go`.
- En Debug, la cible pont ne compile que l'architecture native (`ARCHS = $(NATIVE_ARCH_ACTUAL)`).

## Licences

wireguard-go et wireguard-apple sont MIT ; les patches gardent les en-têtes MIT et
portent la mention « NetHealth patch » (le nom d'Adeona avant le 17/12/2026 : les patches ne sont pas réécrits, leur application en dépend). Le reste du repo est AGPL-3.0-or-later (D9).
