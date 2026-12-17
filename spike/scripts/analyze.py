#!/usr/bin/env python3 -I
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Adeona — spike zéro (§13.3) : analyse d'une capture de measure.sh.

Croise le CSV de bascules écrit par l'app (switches.csv) avec :
  - ping.log            ping -i 0.2 --apple-time vers l'adresse tunnel du VPS
  - ssh-heartbeat.log   battements SSH à travers le tunnel, horodatés localement
  - tunnel-log.ndjson   journal os_log de l'extension (PIN done, handshakes)
  - tcpdump-<if>.log    optionnel, premier paquet WireGuard sur la nouvelle interface

Critères (§13.3) : session SSH intacte sur tous les cycles, perte ≤ 2 s par bascule,
délai de bascule < 500 ms.

Usage : python3 -I analyze.py <dossier-de-capture> [--switches chemin.csv]
        [--max-loss 2.0] [--max-delay 0.5] [--ping-interval 0.2]
"""

import argparse
import csv
import json
import re
import statistics
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

PING_RE = re.compile(r"^(\d{2}):(\d{2}):(\d{2})\.(\d+)\s+\d+ bytes from .*icmp_seq=(\d+).*time=([\d.]+) ms")
TIMEOUT_RE = re.compile(r"^(\d{2}):(\d{2}):(\d{2})\.(\d+)\s+Request timeout for icmp_seq (\d+)")
TCPDUMP_RE = re.compile(r"^(\d{4})-(\d{2})-(\d{2}) (\d{2}):(\d{2}):(\d{2})\.(\d+) ")


def local_offset(epoch: float) -> timedelta:
    return datetime.fromtimestamp(epoch).astimezone().utcoffset() or timedelta()


def parse_ping(path: Path, start_epoch: float):
    """Retourne [(epoch, seq, rtt_ms)] et {seq_timeout}. L'heure apple-time n'a pas de date :
    on part du jour de début de capture et on avance au passage de minuit."""
    replies, timeouts = [], set()
    if not path.exists():
        return replies, timeouts
    day = datetime.fromtimestamp(start_epoch).astimezone().replace(hour=0, minute=0, second=0, microsecond=0)
    last = None
    for line in path.read_text(errors="replace").splitlines():
        m = PING_RE.match(line)
        t = TIMEOUT_RE.match(line)
        mm = m or t
        if not mm:
            continue
        h, mi, s, frac = int(mm.group(1)), int(mm.group(2)), int(mm.group(3)), mm.group(4)
        micro = int(frac.ljust(6, "0")[:6])
        stamp = day.replace(hour=h, minute=mi, second=s, microsecond=micro)
        if last is not None and stamp < last - timedelta(hours=1):
            day += timedelta(days=1)
            stamp += timedelta(days=1)
        last = stamp
        epoch = stamp.timestamp()
        if m:
            replies.append((epoch, int(m.group(5)), float(m.group(6))))
        else:
            timeouts.add(int(t.group(5)))
    return replies, timeouts


def parse_switches(path: Path):
    rows = []
    with path.open(newline="") as f:
        for row in csv.DictReader(f):
            row["epoch"] = int(row["epoch_ms"]) / 1000.0
            rows.append(row)
    return rows


def parse_heartbeat(path: Path):
    beats = []
    if not path.exists():
        return beats
    for line in path.read_text(errors="replace").splitlines():
        parts = line.split(" ", 1)
        try:
            beats.append(float(parts[0]))
        except ValueError:
            continue
    return beats


def parse_tunnel_log(path: Path):
    """[(epoch, message)] du sous-système de l'extension."""
    events = []
    if not path.exists():
        return events
    for line in path.read_text(errors="replace").splitlines():
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            obj = json.loads(line)
        except json.JSONDecodeError:
            continue
        ts = obj.get("timestamp")
        msg = obj.get("eventMessage", "")
        if not ts:
            continue
        try:
            # "2026-11-28 14:21:03.123456+0100"
            dt = datetime.strptime(ts[:26] + ts[-5:], "%Y-%m-%d %H:%M:%S.%f%z")
        except ValueError:
            continue
        events.append((dt.timestamp(), msg))
    return events


def parse_tcpdump(path: Path):
    stamps = []
    for line in path.read_text(errors="replace").splitlines():
        m = TCPDUMP_RE.match(line)
        if not m:
            continue
        y, mo, d, h, mi, s, frac = tuple(int(x) for x in m.groups()[:6]) + (m.group(7),)
        dt = datetime(y, mo, d, h, mi, s, int(frac.ljust(6, "0")[:6])).astimezone()
        stamps.append(dt.timestamp())
    return stamps


def first_at_or_after(values, t):
    for v in values:
        if v >= t:
            return v
    return None


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("outdir", type=Path)
    ap.add_argument("--switches", type=Path)
    ap.add_argument("--max-loss", type=float, default=2.0, help="perte max tolérée par bascule, en secondes")
    ap.add_argument("--max-delay", type=float, default=0.5, help="délai max commande → premier paquet, en secondes")
    ap.add_argument("--ping-interval", type=float, default=0.2)
    args = ap.parse_args()

    out: Path = args.outdir
    switches_path = args.switches or (out / "switches.csv")
    if not switches_path.exists():
        sys.exit(f"CSV de bascules introuvable : {switches_path}")

    start_epoch = float((out / "start-epoch").read_text().strip()) if (out / "start-epoch").exists() else None
    switches = parse_switches(switches_path)
    pins = [r for r in switches if r["event"] == "pin"]
    if not pins:
        sys.exit("aucune bascule dans le CSV")
    if start_epoch is None:
        start_epoch = pins[0]["epoch"] - 60

    replies, timeouts = parse_ping(out / "ping.log", start_epoch)
    reply_epochs = [r[0] for r in replies]
    beats = parse_heartbeat(out / "ssh-heartbeat.log")
    tunnel_events = parse_tunnel_log(out / "tunnel-log.ndjson")
    tcpdump = {p.stem.removeprefix("tcpdump-"): parse_tcpdump(p) for p in out.glob("tcpdump-*.log")}

    ends = [r["epoch"] for r in switches if r["event"] in ("end", "cancelled")]
    run_end = max(ends) if ends else (pins[-1]["epoch"] + 30)

    print(f"Capture : {out}")
    print(f"Bascules : {len(pins)} · réponses ping : {len(replies)} · timeouts ping : {len(timeouts)} · battements SSH : {len(beats)}")
    if tunnel_events:
        print(f"Journal extension : {len(tunnel_events)} événements")
    print()

    header = f"{'#':>3} {'cycle':>5} {'→ iface':<14} {'ok':>2} {'ext ms':>7} {'app ms':>7} {'1er ping s':>10} {'trou s':>7} {'perdus':>6} {'1er pkt s':>9} {'ext PIN s':>9}"
    print(header)
    print("-" * len(header))

    gaps, delays, first_pkts, lost_counts, failures = [], [], [], [], 0
    for i, pin in enumerate(pins, 1):
        t = pin["epoch"]
        ok = pin.get("ok") == "1"
        if not ok:
            failures += 1
        before = [r for r in replies if r[0] < t]
        after = [r for r in replies if r[0] >= t]
        delay = gap = lost = None
        if after:
            delay = after[0][0] - t
            if before:
                gap = after[0][0] - before[-1][0]
                lost = max(0, after[0][1] - before[-1][1] - 1)
        first_pkt = None
        if pin["if_name"] in tcpdump:
            fp = first_at_or_after(tcpdump[pin["if_name"]], t - 0.05)
            if fp is not None:
                first_pkt = max(0.0, fp - t)
        ext_pin = None
        for te, msg in tunnel_events:
            if te >= t - 0.5 and "PIN done" in msg:
                ext_pin = te - t
                break
        if gap is not None:
            gaps.append(gap)
        if delay is not None:
            delays.append(delay)
        if first_pkt is not None:
            first_pkts.append(first_pkt)
        if lost is not None:
            lost_counts.append(lost)

        def fmt(v, w, prec=2):
            return f"{v:>{w}.{prec}f}" if v is not None else f"{'—':>{w}}"

        print(f"{i:>3} {pin['cycle']:>5} {pin['if_name']:<14} {'✓' if ok else '✗':>2} "
              f"{fmt(float(pin['provider_ms']) if pin['provider_ms'] else None, 7, 1)} "
              f"{fmt(float(pin['roundtrip_ms']) if pin['roundtrip_ms'] else None, 7, 1)} "
              f"{fmt(delay, 10)} {fmt(gap, 7)} {str(lost) if lost is not None else '—':>6} {fmt(first_pkt, 9)} {fmt(ext_pin, 9)}")

    print()
    # Perte par bascule = trou observé moins l'intervalle nominal du ping.
    losses = [max(0.0, g - args.ping_interval) for g in gaps]
    ssh_ok, ssh_note = evaluate_ssh(beats, pins, run_end)

    def stat(values, label, unit="s"):
        if not values:
            return f"{label}: aucune donnée"
        return f"{label}: max {max(values):.2f} {unit} · médiane {statistics.median(values):.2f} {unit} · n={len(values)}"

    print(stat(losses, "Perte par bascule (trou − intervalle ping)"))
    print(stat(delays, "Délai commande → première réponse ping"))
    print(stat(first_pkts, "Délai commande → premier paquet WireGuard sur la nouvelle interface (tcpdump)"))
    if lost_counts:
        print(f"Paquets ping perdus par bascule : max {max(lost_counts)} · total {sum(lost_counts)}")
    print(f"Session SSH : {'intacte' if ssh_ok else 'ROMPUE'} — {ssh_note}")
    print()

    criteria = []
    criteria.append(("session SSH intacte", ssh_ok if beats else None))
    criteria.append((f"perte ≤ {args.max_loss:.1f} s à chaque bascule", (max(losses) <= args.max_loss) if losses else None))
    delay_source = first_pkts if first_pkts else delays
    delay_label = "premier paquet tcpdump" if first_pkts else "première réponse ping (sans tcpdump, borne haute)"
    criteria.append((f"délai de bascule < {args.max_delay * 1000:.0f} ms ({delay_label})", (max(delay_source) < args.max_delay) if delay_source else None))
    criteria.append(("toutes les commandes PIN acceptées", failures == 0))

    verdict = True
    for label, result in criteria:
        mark = "✓" if result else ("?" if result is None else "✗")
        if result is None:
            mark_note = " (non mesuré)"
        else:
            mark_note = ""
        print(f"  {mark} {label}{mark_note}")
        if result is False:
            verdict = False
    print()
    print("VERDICT §13.3 :", "RÉUSSI" if verdict else "ÉCHEC", "(critères non mesurés exclus)" if any(r is None for _, r in criteria) else "")

    unmeasured = [l for l, r in criteria if r is None]
    if unmeasured:
        print("Non mesuré :", "; ".join(unmeasured))


def evaluate_ssh(beats, pins, run_end):
    if not beats:
        return False, "pas de battement capturé (option -s de measure.sh non utilisée ?)"
    if beats[0] > pins[0]["epoch"]:
        return False, "la session SSH n'était pas établie avant la première bascule"
    worst = 0.0
    worst_at = None
    for a, b in zip(beats, beats[1:]):
        if b - a > worst:
            worst, worst_at = b - a, a
    if beats[-1] < run_end - 3:
        return False, f"dernier battement {run_end - beats[-1]:.0f} s avant la fin du protocole"
    if worst > 10:
        where = datetime.fromtimestamp(worst_at).astimezone().strftime("%H:%M:%S")
        return False, f"trou de {worst:.1f} s dans les battements à {where}"
    return True, f"battements continus, plus grand trou {worst:.1f} s"


if __name__ == "__main__":
    main()
