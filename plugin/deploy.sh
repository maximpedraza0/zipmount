#!/bin/bash
# deploy.sh VERSIÓN — empaqueta, comprueba en el servidor de pruebas (PHP, bash, Python y ejecución
# de las páginas) y SOLO si todo pasa, instala el plugin allí. Si algo falla, no se instala nada.
# Servidor: variable ZIPMOUNT_SERVER o SERVER=… en plugin/deploy.conf (no va al repositorio);
# es un destino de ssh/scp (alias de ~/.ssh/config o root@host) con unRAID y zipmount instalado.
set -euo pipefail
cd "$(dirname "$0")"
VER=${1:?falta la versión}
SERVER=${ZIPMOUNT_SERVER:-}
[ -z "$SERVER" ] && [ -f deploy.conf ] && SERVER=$(sed -n 's/^SERVER=//p' deploy.conf | tr -d "\"'" | head -1)
[ -n "$SERVER" ] || { echo "falta el servidor: ZIPMOUNT_SERVER=host $0 $VER, o SERVER=host en plugin/deploy.conf" >&2; exit 2; }
# Cada orden del «case» final de zipmount.sh debe llamar a una función que exista
# (la 15k borró «arranque» al sustituir por error «quita_autoarranque»: nadie arrancaba Plex).
python3 - src/scripts/zipmount.sh <<'PY'
import re, sys
s = open(sys.argv[1]).read()
funcs = set(re.findall(r'^([a-z_]+)\(\) \{', s, re.M))
caso = s[s.rindex('case ${1:-} in'):]
llamadas = set(re.findall(r'\)\s+(?:if [^;]*; then\s+)?([a-z_]+)[ ;"]', caso)) - {'printf', 'sed', 'montado', 'f', 'exit', 'echo'}
faltan = sorted(llamadas - funcs)
if faltan: sys.exit(f'zipmount.sh: el case llama a funciones que no existen: {faltan}')
PY
./build.sh "$VER" | tail -1
TGZ=../dist/zipmount-$VER.tgz
scp -q "$TGZ" "$SERVER":/tmp/zipmount-prueba.tgz 2>/dev/null
ssh "$SERVER" 'bash -s' 2>/dev/null <<'REMOTO'
set -u
D=$(mktemp -d /tmp/zmlint.XXXX); trap 'rm -rf "$D"' EXIT
tar --warning=no-timestamp -xzf /tmp/zipmount-prueba.tgz -C "$D" && rm -f /tmp/zipmount-prueba.tgz
mal=0
for f in "$D"/include/*.php; do php -l "$f" >/dev/null 2>&1 || { php -l "$f" 2>&1 | head -2; mal=1; }; done
for p in "$D"/*.page; do
	sed '1,/^---$/d' "$p" > "$D/x.php"
	php -l "$D/x.php" >/dev/null 2>&1 || { echo "${p##*/}:"; php -l "$D/x.php" 2>&1 | head -2; mal=1; }
done
for s in "$D"/scripts/*.sh "$D"/event/*; do bash -n "$s" || mal=1; done
/usr/local/zipmount/ratarmount/opt/python3.14/bin/python3.14 -c "import ast,sys; ast.parse(open(sys.argv[1]).read())" "$D/scripts/comprime.py" || mal=1
exit $mal
REMOTO
echo "comprobaciones OK: instalo $VER"
scp -q "$TGZ" "$SERVER":/boot/config/plugins/zipmount/ 2>/dev/null
scp -q ../dist/zipmount.plg "$SERVER":/tmp/zipmount.plg 2>/dev/null
ssh "$SERVER" 'plugin install /tmp/zipmount.plg forced 2>&1 | grep -E "installed|ERROR|error"' 2>/dev/null
# ejecución real de cada página, como la webGUI: ningún aviso de PHP
ssh "$SERVER" 'for p in /usr/local/emhttp/plugins/zipmount/ZipMount?*.page; do sed "1,/^---$/d" "$p" > /tmp/zmp.php; php -d display_errors=1 -d error_reporting=E_ALL -r "\$var=[\"mdState\"=>\"STARTED\",\"csrf_token\"=>\"x\"]; \$GLOBALS[\"var\"]=\$var; ob_start(); include \"/tmp/zmp.php\"; \$o=ob_get_clean(); if (preg_match(\"/(Warning|Notice|Fatal|Deprecated|Parse error)[^\\n]*/\", \$o, \$m)) { echo basename(\"$p\").\": \".\$m[0].\"\n\"; exit(1); }" || exit 1; done; rm -f /tmp/zmp.php; echo "páginas OK"' 2>/dev/null
