#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Adeona — spike zéro (CDC §13.3), côté VPS : la vue indépendante du Mac.
#
#   capture.log    chaque datagramme WireGuard de/vers l'IP publique du VPS (tcpdump -tt),
#                  hors Tailscale (41641) — dit DEPUIS QUELLE ADRESSE:PORT le Mac émet
#   endpoints.log  toutes les 0,5 s : endpoint et dernier handshake de chaque pair, tels
#                  que WireGuard les voit (`wg show wg0 endpoints|latest-handshakes`)
#
# Lecture : adresse publique qui change = le tunnel a bien changé d'interface ;
# même adresse, PORT inchangé = épinglage appliqué à chaud ; nouveau port = sockets
# recréées (BindUpdate).
#
# Lancement depuis le Mac (par le tailnet, PAS par le tunnel mesuré) :
#   ssh debian@<hub> 'bash -s' < vps/capture.sh            # 30 min par défaut
#   ssh debian@<hub> 'bash -s -- 3600' < vps/capture.sh    # durée en secondes
# Récupération :
#   scp -r debian@<hub>:adeona-spike/<horodatage> <dossier du run>/vps
#
# Arrêt : la durée, ou Ctrl-C (le timeout côté VPS borne tout, même si SSH tombe).

set -u
DURATION="${1:-1800}"
IFACE="${NH_VPS_IFACE:-ens3}"
WG="${NH_WG_IFACE:-wg0}"
V4="${NH_VPS_V4:-203.0.113.7}"
V6="${NH_VPS_V6:-2001:db8::25a}"

OUT="$HOME/adeona-spike/$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$OUT"
{
  echo "start_epoch=$(date +%s.%N | cut -c1-14)"
  echo "duration_s=$DURATION"
  echo "iface=$IFACE wg=$WG v4=$V4 v6=$V6"
  echo "chrony=$(chronyc tracking 2>/dev/null | awk -F': ' '/System time/{print $2}')"
  echo "timesync=$(timedatectl show -p NTPSynchronized --value 2>/dev/null)"
} > "$OUT/meta.txt"

# -p : pas de mode promiscuité. Le segment réseau d'un hébergeur peut montrer le trafic WireGuard
# d'autres clients : sans filtre sur NOS adresses, on croirait voir ses paquets.
sudo timeout "$DURATION" tcpdump -p -i "$IFACE" -n -tt -l \
  "udp and not port 41641 and (host $V4 or host $V6) and (port 51820 or port 443 or port 4500)" \
  > "$OUT/capture.log" 2>/dev/null &
TPID=$!

(
  end=$(( $(date +%s) + DURATION ))
  while [ "$(date +%s)" -lt "$end" ]; do
    t=$(date +%s.%N | cut -c1-14)
    sudo wg show "$WG" endpoints | while read -r k e; do
      h=$(sudo wg show "$WG" latest-handshakes | awk -v k="$k" '$1==k{print $2}')
      echo "$t $k $e $h"
    done
    sleep 0.5
  done
) > "$OUT/endpoints.log" &
EPID=$!

# Résumé : chaque changement de la source des datagrammes REÇUS (adresse ou port),
# avec l'heure UTC et le silence qui l'a précédé. C'est la lecture « vue du hub »
# de chaque bascule, indépendante de l'horloge et des journaux du Mac.
summarize() {
  # LC_ALL=C : sous une locale à virgule décimale, awk tronque « 1795848638.123 » à l'entier.
  LC_ALL=C awk -v v4="$V4" -v v6="$V6" '
    $2 ~ /^IP6?$/ {
      src = $3; dst = $5; sub(/:$/, "", dst)
      dh = dst; sub(/\.[0-9]+$/, "", dh)
      if (dh != v4 && dh != v6) next
      sh = src; sp = src; sub(/\.[0-9]+$/, "", sh); sub(/^.*\./, "", sp)
      t = $1 + 0
      if (sh != lh || sp != lp) {
        kind = (lh == "") ? "début" : (sh != lh ? "ADRESSE" : "port")
        gap = (lt == "") ? 0 : t - lt
        cmd = "date -u -d @" int(t) " +%H:%M:%S"; cmd | getline hms; close(cmd)
        printf "%s.%03d UTC  %-7s  %s:%s   (silence avant : %.3f s)\n", hms, (t - int(t)) * 1000, kind, sh, sp, gap
        n++
      }
      lh = sh; lp = sp; lt = t
    }
    END { if (!n) print "aucun datagramme reçu des pairs" }
  ' "$OUT/capture.log" | tee "$OUT/summary.txt"
}

finish() {
  echo "end_epoch=$(date +%s.%N | cut -c1-14)" >> "$OUT/meta.txt"
  echo "--- changements de source vus par le VPS"
  summarize
  echo "sortie : $OUT"
}

trap 'sudo kill $TPID 2>/dev/null; kill $EPID 2>/dev/null; finish; exit 0' INT TERM HUP
echo "capture VPS en cours ($DURATION s) : $OUT"
wait $TPID
kill $EPID 2>/dev/null
finish
