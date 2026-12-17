# Spike zéro — le banc de mesure de l'épinglage (CDC §13)

Ce dossier a servi à prouver, avant d'écrire l'interface, qu'un tunnel WireGuard embarqué dans
une extension système peut être **épinglé sur une interface choisie et ré-épinglé à chaud sans
perdre la session** (critères du §13.3 : session SSH intacte sur dix cycles, perte ≤ 2 s par
bascule, délai < 500 ms). L'app et l'extension en sont sorties le 30/11/2026 pour `../app/` ;
restent ici le banc de mesure et ce dont la construction a besoin.

## Contenu

| Chemin | Rôle |
| --- | --- |
| `patches/`, `vendor.lock` | le fork « léger » de WireGuard : patches `git am` et SHA amont (voir [`../docs/wireguard-patch.md`](../docs/wireguard-patch.md)) |
| `scripts/bootstrap-vendor.sh` | reconstruit `vendor/` (clones amont aux SHA figés, puis patches) ; nécessaire à toute construction |
| `scripts/measure.sh` | capture pendant un protocole de bascule : ping horodaté vers le hub par le tunnel, battement SSH, journal de l'extension, tcpdump facultatif |
| `scripts/analyze.py` | croise la capture et le CSV de bascules de l'app, imprime une table par bascule et le verdict du §13.3 |
| `vps/wg0.conf.example` | côté hub : configuration minimale d'un hub WireGuard à un seul pair |
| `vps/capture.sh` | côté hub : capture des datagrammes reçus, pour voir chaque bascule « vue du hub » |

## Mesurer une bascule

1. Démarrer le tunnel dans l'app.
2. Lancer la capture, en donnant l'adresse du hub dans le tunnel et, si l'on veut le battement
   SSH, un compte sur le hub :
   ```sh
   ADEONA_BUNDLE_ID=org.example.adeona \
     scripts/measure.sh -t 10.8.0.1 -s user@10.8.0.1 -i en0 -i en3
   ```
   `ADEONA_BUNDLE_ID` est l'identifiant de votre app (il donne le sous-système du journal de
   l'extension). Le script demande `sudo` au départ pour le journal et tcpdump ; ne le lancez pas
   tout entier sous `sudo` : le ping et la session SSH doivent rester à l'utilisateur.
3. Jouer les bascules depuis l'app (banc d'essai), puis Ctrl-C.
4. `python3 -I scripts/analyze.py <dossier-de-capture>` ; `measure.sh` l'appelle déjà à la fin.

Côté hub, `wg show` doit montrer l'endpoint du Mac changer d'adresse source à chaque bascule
**sans** nouveau handshake.

## Dépannage

- **Extension hors `/Applications`** : une extension système ne s'active que depuis
  `/Applications` ; le mode développeur (`systemextensionsctl developer on`) exige de désactiver
  SIP. Installer l'app dans `/Applications` après chaque build (voir le README racine).
- **Pas de handshake** : clé publique du Mac absente du `wg0.conf` du hub, port UDP fermé, ou
  réseau qui filtre l'UDP.
- **Journal de l'extension vide** : l'extension tourne en root ; sans privilèges, `log show` et
  `log stream` ne montrent rien d'elle. Préfixer par `sudo` :
  `sudo log show --last 5m --info --predicate 'subsystem == "<identifiant de l app>.tunnel"'`.
  Les messages de wireguard-go (handshakes, « UDP sockets pinned to interface index N ») sont
  dans le même sous-système, catégorie `wireguard-go`.
