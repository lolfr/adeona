#!/bin/zsh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Reconstruit spike/vendor/ : clone des dépôts amont aux SHA de vendor.lock, branche nethealth-boundif,
# application des patches de spike/patches/<projet>/ avec git am.
#
# Usage : spike/scripts/bootstrap-vendor.sh [--force]   (--force supprime un vendor/ existant)

set -eu
SPIKE_DIR=${0:A:h:h}
VENDOR="$SPIKE_DIR/vendor"
LOCK="$SPIKE_DIR/vendor.lock"

if [[ "${1:-}" == "--force" ]]; then
  chmod -R u+w "$VENDOR" 2>/dev/null || true
  rm -rf "$VENDOR"
fi
mkdir -p "$VENDOR"

while read -r name url sha; do
  [[ -z "$name" || "$name" == \#* ]] && continue
  dest="$VENDOR/$name"
  if [[ -d "$dest/.git" ]]; then
    echo "· $name déjà présent, ignoré (utiliser --force pour reconstruire)"
    continue
  fi
  echo "· clone $name @ ${sha:0:12}"
  git init -q "$dest"
  git -C "$dest" remote add origin "$url"
  git -C "$dest" fetch -q --depth 1 origin "$sha"
  git -C "$dest" checkout -q -b nethealth-boundif FETCH_HEAD
  patches=("$SPIKE_DIR"/patches/"$name"/*.patch(N))
  if (( ${#patches} )); then
    echo "  applique ${#patches} patch(es)"
    git -C "$dest" -c user.name="adeona-bootstrap" -c user.email="bootstrap@adeona.local" am -q "${patches[@]}"
  fi
done < "$LOCK"

echo "vendor prêt : $VENDOR"
