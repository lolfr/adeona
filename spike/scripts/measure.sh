#!/bin/zsh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Adeona — spike zéro (§13.3) : capture pendant le protocole de bascule.
#
# Lance en parallèle, jusqu'à Ctrl-C :
#   - ping -i 0.2 horodaté vers l'adresse tunnel du VPS (perte et délai par bascule)
#   - une session SSH à travers le tunnel qui émet un battement par seconde (session intacte ?)
#   - le journal os_log de l'extension (horodatage des PIN côté extension, handshakes)
#   - optionnel : tcpdump sur chaque interface candidate (premier paquet WireGuard sur la nouvelle interface),
#     relancé si l'interface disparaît puis revient (iPhone débranché)
# puis appelle analyze.py avec le CSV de bascules écrit PENDANT la capture ; sans protocole joué,
# écrit un résumé (pings perdus, trou SSH) au lieu d'analyser un ancien CSV. Le journal de la
# surveillance continue (monitor-*.csv) écrit pendant la capture est copié dans le dossier.
#
# Usage :
#   scripts/measure.sh -t 10.8.0.1 [-s debian@10.8.0.1] [-p 51820] [-i en0 -i en3] [-o dossier] [-c switches.csv]
#
# Ordre des opérations : démarrer le tunnel dans l'app, lancer ce script, puis « Lancer le protocole »
# dans l'app ; Ctrl-C ici quand le protocole est terminé.

set -u
setopt NO_UNSET

TARGET=""
SSH_DEST=""
WG_PORT=51820
IFACES=()
OUT=""
SWITCHES=""

usage() { sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }

while getopts "t:s:p:i:o:c:h" opt; do
  case $opt in
    t) TARGET=$OPTARG ;;
    s) SSH_DEST=$OPTARG ;;
    p) WG_PORT=$OPTARG ;;
    i) IFACES+=("$OPTARG") ;;
    o) OUT=$OPTARG ;;
    c) SWITCHES=$OPTARG ;;
    *) usage ;;
  esac
done
[[ -z "$TARGET" ]] && usage

SCRIPT_DIR=${0:A:h}
STAMP=$(date +%Y%m%dT%H%M%S)
OUT=${OUT:-"$HOME/Library/Logs/AdeonaSpike/run-$STAMP"}
mkdir -p "$OUT"
PIDS=()

echo "sortie : $OUT"
python3 -I -c 'import time; print(f"{time.time():.3f}")' > "$OUT/start-epoch"
echo "$TARGET" > "$OUT/ping-target"

# L'extension tourne en root : sans sudo, `log stream` ne voit aucune de ses lignes (vérifié sur
# macOS 27, même `launchd` est invisible à un utilisateur non privilégié). sudo sert aussi à tcpdump.
SUDO=""
echo "sudo requis pour le journal de l'extension${IFACES:+ et tcpdump}"
if sudo -v; then
  SUDO=sudo
else
  echo "sudo refusé : le journal de l'extension sera vide (colonne « ext PIN s » absente)"
  (( ${#IFACES} )) && { echo "tcpdump ignoré"; IFACES=(); }
fi

# 1. ping horodaté (heure locale, microsecondes) ; les timeouts sont aussi imprimés par ping macOS.
ping -i 0.2 --apple-time "$TARGET" > "$OUT/ping.log" 2>&1 &
PIDS+=($!)

# 2. battement SSH à travers le tunnel, horodaté localement à la réception.
if [[ -n "$SSH_DEST" ]]; then
  ssh -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=3 \
      "$SSH_DEST" 'while :; do date -u +%Y-%m-%dT%H:%M:%S.%NZ; sleep 1; done' 2> "$OUT/ssh-stderr.log" \
    | python3 -I -u -c 'import sys,time
for line in sys.stdin:
    sys.stdout.write(f"{time.time():.3f} {line}")' > "$OUT/ssh-heartbeat.log" &
  PIDS+=($!)
fi

# 3. journal de l'extension (sous-système <identifiant de l'app>.tunnel ; ADEONA_BUNDLE_ID dans l'environnement).
SUBSYSTEM="${ADEONA_BUNDLE_ID:-${NETHEALTH_BUNDLE_ID:-org.example.adeona}}.tunnel"
$SUDO log stream --style ndjson --predicate "subsystem == \"$SUBSYSTEM\"" > "$OUT/tunnel-log.ndjson" 2> "$OUT/log-stream-stderr.log" &
PIDS+=($!)

# 4. tcpdump par interface (optionnel). tcpdump s'arrête quand son interface disparaît (iPhone
#    débranché : plus rien capturé sur en3 après 12:58 le 30/11) : une boucle le relance chaque
#    seconde, en ajoutant au même fichier. `sudo -n` : jamais d'invite en arrière-plan.
for IF in "${IFACES[@]}"; do
  : > "$OUT/tcpdump-$IF.log"
  (
    while :; do
      sudo -n tcpdump -i "$IF" -nn -tttt -l -q "udp port $WG_PORT" >> "$OUT/tcpdump-$IF.log" 2>> "$OUT/tcpdump-$IF.stderr"
      print -r -- "$(date +%H:%M:%S) tcpdump $IF terminé (interface absente ?), relance dans 1 s" >> "$OUT/tcpdump-$IF.stderr"
      sleep 1
    done
  ) &
  PIDS+=($!)
done

# L'autorisation sudo expire au bout de 5 min : la rafraîchir, sinon les relances de tcpdump
# échoueraient en silence après un débranchement tardif.
if [[ -n "$SUDO" ]]; then
  ( while :; do sudo -n -v 2>/dev/null; sleep 60; done ) &
  PIDS+=($!)
fi

# 5. Routes par défaut (scopées comprises, drapeau I) et état des liens, chaque seconde.
#    Né de la séance 1 du 30/11 : un PIN sur en2 a donné 32 s de « network is unreachable »,
#    sans qu'on puisse dire si la route scopée de en2 avait disparu.
(
  while :; do
    t=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
    routes=$(netstat -rn -f inet | awk '$1 == "default" { printf "%s %s %s;", $NF, $2, $3 }')
    links=""
    for IF in "${IFACES[@]}"; do
      links+="$IF=$(ifconfig "$IF" 2>/dev/null | awk '/status:/ { print $2 }') "
    done
    print -r -- "$t | $routes | $links"
    sleep 1
  done
) > "$OUT/routes.log" &
PIDS+=($!)

# 6. Journal réseau du système (DHCP, routes, liens) : sans sudo, invisible.
if [[ -n "$SUDO" ]]; then
  $SUDO log stream --style ndjson --predicate 'process == "configd" OR subsystem == "com.apple.IPConfiguration" OR (process == "kernel" AND (eventMessage CONTAINS[c] "link" OR eventMessage CONTAINS[c] "en2" OR eventMessage CONTAINS[c] "en0"))' \
    > "$OUT/network-log.ndjson" 2> "$OUT/network-log-stderr.log" &
  PIDS+=($!)
fi

cleanup() {
  echo
  echo "arrêt de la capture…"
  for pid in "${PIDS[@]}"; do kill "$pid" 2>/dev/null; done
  # Les processus lancés via sudo ne reçoivent pas le kill ci-dessus (ils sont root).
  if [[ -n "$SUDO" ]]; then
    sudo pkill -f "log stream --style ndjson" 2>/dev/null
    (( ${#IFACES} )) && sudo pkill -f "tcpdump -i" 2>/dev/null
  fi
  sleep 1
  local logs="$HOME/Library/Logs/AdeonaSpike" f
  # Journal de la surveillance continue écrit pendant la capture.
  for f in "$logs"/monitor-*.csv(N); do
    [[ "$f" -nt "$OUT/start-epoch" ]] && cp "$f" "$OUT/"
  done
  # Seul un CSV de bascules modifié PENDANT la capture compte : le 30/11, un CSV d'un protocole
  # joué deux heures plus tôt a été repris et le rapport n'avait aucun sens.
  if [[ -z "$SWITCHES" ]]; then
    for f in $(ls -t "$logs"/switches-*.csv 2>/dev/null); do
      [[ "$f" -nt "$OUT/start-epoch" ]] && { SWITCHES=$f; break; }
    done
  fi
  if [[ -n "$SWITCHES" && -f "$SWITCHES" ]]; then
    cp "$SWITCHES" "$OUT/switches.csv"
    echo "analyse avec $SWITCHES"
    python3 -I "$SCRIPT_DIR/analyze.py" "$OUT" | tee "$OUT/report.txt"
  else
    echo "aucun protocole joué pendant la capture : résumé sans analyse par bascule"
    summarize | tee "$OUT/report.txt"
  fi
  exit 0
}

# Résumé d'une capture sans protocole (surveillance, débranchement, attente) : pings perdus,
# plus longue série d'affilée, plus grand trou du battement SSH.
summarize() {
  python3 -I - "$OUT" <<'PY'
import os, sys
out = sys.argv[1]
lines = open(os.path.join(out, "ping.log"), errors="replace").read().splitlines()
replies = sum("bytes from" in l for l in lines)
timeouts = run = worst = 0
for l in lines:
    if "Request timeout" in l:
        timeouts += 1
        run += 1
        worst = max(worst, run)
    elif "bytes from" in l:
        run = 0
print(f"Capture : {out}")
print(f"Pings : {replies} réponses, {timeouts} perdus, plus longue série perdue d'affilée : {worst} (≈ {worst * 0.2:.1f} s)")
hb = os.path.join(out, "ssh-heartbeat.log")
if os.path.exists(hb):
    beats = []
    for l in open(hb, errors="replace"):
        try:
            beats.append(float(l.split(" ", 1)[0]))
        except ValueError:
            pass
    gap = max((b - a for a, b in zip(beats, beats[1:])), default=0.0)
    err = open(os.path.join(out, "ssh-stderr.log")).read().strip() if os.path.exists(os.path.join(out, "ssh-stderr.log")) else ""
    print(f"Session SSH : {len(beats)} battements, plus grand trou {gap:.1f} s · {'ROMPUE : ' + err if err else 'aucune erreur'}")
mon = sorted(f for f in os.listdir(out) if f.startswith("monitor-") and f.endswith(".csv"))
for m in mon:
    events = [l.split(",")[2] for l in open(os.path.join(out, m)).read().splitlines()[1:] if l.count(",") >= 2]
    counts = {e: events.count(e) for e in sorted(set(events))}
    print(f"Surveillance ({m}) : " + (", ".join(f"{k} {v}" for k, v in counts.items()) or "aucun événement"))
PY
}
trap cleanup INT TERM

echo "capture en cours (ping → $TARGET${SSH_DEST:+, ssh → $SSH_DEST}, log stream${IFACES:+, tcpdump ${IFACES[*]}})."
echo "Dans l'app : « Lancer le protocole ». Ctrl-C ici à la fin."
wait
