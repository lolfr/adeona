#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Met à jour les catalogues de textes (.xcstrings) d'après le code : ajoute les textes nouveaux,
# marque ceux qui ont disparu (« stale »), garde les traductions. Cadrage du 14/12, I1.
#
# Usage : scripts/sync-strings.sh [dossier de build]
# Compile l'app (sans signer) dans un dossier temporaire, puis passe les relevés de textes du
# compilateur (*.stringsdata) à `xcstringstool sync`. Xcode fait la même chose de lui-même quand
# on compile depuis son interface ; ce script sert en ligne de commande et à la CI.

set -euo pipefail
cd "$(dirname "$0")/.."
BUILD="${1:-$(mktemp -d -t adeona-strings)}"
mkdir -p "$BUILD"

(cd app && xcodegen generate >/dev/null)
xcodebuild -project app/Adeona.xcodeproj -scheme Adeona -configuration Debug \
    -derivedDataPath "$BUILD" CODE_SIGNING_ALLOWED=NO SWIFT_EMIT_LOC_STRINGS=YES build >"$BUILD/build.log" 2>&1 \
    || { grep -E " error:" "$BUILD/build.log" | sort -u | head -20; echo "compilation échouée : $BUILD/build.log" >&2; exit 1; }

sync() {  # catalogue, motif du dossier d'objets de la cible
    local catalog=$1 objects=$2 files
    files=$(find "$BUILD/Build/Intermediates.noindex" -path "$objects" -name '*.stringsdata' | sort)
    [ -n "$files" ] || { echo "aucun relevé pour $catalog" >&2; exit 1; }
    # shellcheck disable=SC2086
    xcrun xcstringstool sync "$catalog" --stringsdata $files
    echo "$catalog : $(xcrun xcstringstool print "$catalog" | wc -l | tr -d ' ') textes"
}

sync AdeonaCore/Sources/AdeonaCore/Resources/Localizable.xcstrings '*/AdeonaCore.build/*'
sync app/App/Localizable.xcstrings '*/Adeona.build/*/Adeona.build/*'
[ -n "${1:-}" ] || rm -rf "$BUILD"
