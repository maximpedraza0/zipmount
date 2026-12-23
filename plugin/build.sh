#!/bin/bash
# build.sh [VERSIÓN] — empaqueta src/ en dist/zipmount-VERSIÓN.tgz y genera dist/zipmount.plg
set -euo pipefail
cd "$(dirname "$0")"
VER=${1:-$(date +%Y.%m.%d)}
mkdir -p ../dist
TGZ=../dist/zipmount-$VER.tgz
# tar reproducible: orden fijo, dueño root, fecha del último commit
tar --sort=name --exclude=__pycache__ --exclude="*.pyc" --owner=0 --group=0 --numeric-owner --mtime="@$(git log -1 --format=%ct)" \
    -C src -czf "$TGZ" .
SHA=$(sha256sum "$TGZ" | cut -d' ' -f1)
sed -e "s/@VERSION@/$VER/g" -e "s/@SHA256@/$SHA/" zipmount.plg.in > ../dist/zipmount.plg
xmllint --noout ../dist/zipmount.plg 2>/dev/null && echo "plg XML OK" || echo "(sin xmllint o XML inválido)"
echo "$TGZ  $SHA"
