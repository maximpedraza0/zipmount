#!/bin/bash
# instala.sh — lo ejecuta el .plg al instalar el plugin y en cada arranque de unRAID.
#   1. Extrae ratarmount (AppImage guardado en el USB) a RAM y le aplica el parche UTF-8.
#   2. Crea zipmount.cfg si no existe y el cron del escaneo.
#   3. Si el array ya está en marcha (instalación en caliente), lanza una pasada.
set -u

PLUG=/usr/local/emhttp/plugins/zipmount
CFGDIR=/boot/config/plugins/zipmount
RAM=/usr/local/zipmount/ratarmount

paso() { echo "[zipmount] $*"; }

# ---------------------------------------------------------------- 1. ratarmount en RAM
IMG=$(ls "$CFGDIR"/ratarmount-*-x86_64.AppImage 2>/dev/null | sort -V | tail -1)
[ -n "$IMG" ] || { paso "ERROR: falta el AppImage de ratarmount en $CFGDIR"; exit 1; }
sello="${IMG##*/}:$(stat -c %s "$IMG")"
if [ -x "$RAM/AppRun" ] && [ "$(cat "$RAM/.origen" 2>/dev/null)" = "$sello" ]; then
	paso "ratarmount ya está en RAM (${IMG##*/})"
elif [ -x "$RAM/AppRun" ] && pgrep -f "^[^ ]*$RAM/" >/dev/null; then
	paso "hay montajes usando ratarmount en RAM; la versión nueva se pondrá en el próximo arranque"
else
	paso "extrayendo ${IMG##*/} a RAM"
	tmp=$(mktemp -d /usr/local/zipmount.XXXX)
	cp "$IMG" "$tmp/r.AppImage" && chmod +x "$tmp/r.AppImage"
	if (cd "$tmp" && ./r.AppImage --appimage-extract >/dev/null 2>&1); then
		rm -rf "$RAM"; mkdir -p "${RAM%/*}"; mv "$tmp/squashfs-root" "$RAM"
		printf '%s\n' "$sello" > "$RAM/.origen"
	else
		paso "ERROR: no se pudo extraer el AppImage"
	fi
	rm -rf "$tmp"
fi

# Parche: zips con nombres UTF-8 sin la marca 0x800 (Info-ZIP en Linux, macOS); si no es UTF-8, cp437
ZPY=$(find "$RAM/opt" -path '*ratarmountcore/mountsource/formats/zip.py' 2>/dev/null | head -1)
if [ -n "$ZPY" ]; then
	"$RAM/opt/python3.14/bin/python3.14" - "$ZPY" <<'EOF' && paso "parche UTF-8 aplicado" || paso "AVISO: el parche UTF-8 no encaja"
import sys
p = sys.argv[1]; s = open(p).read()
old = "        self.fileObject = zipfile.ZipFile(fileOrPath, 'r')\n"
new = ("        # zipmount: nombres UTF-8 sin la marca 0x800 (Info-ZIP en Linux, macOS); si no es UTF-8, cp437\n"
       "        try:\n"
       "            self.fileObject = zipfile.ZipFile(fileOrPath, 'r', metadata_encoding='utf-8')\n"
       "        except UnicodeDecodeError:\n"
       "            if hasattr(fileOrPath, 'seek'):\n"
       "                fileOrPath.seek(0)\n"
       "            self.fileObject = zipfile.ZipFile(fileOrPath, 'r')\n")
if "metadata_encoding='utf-8'" in s:
    sys.exit(0)
if s.count(old) != 1:
    sys.exit(1)
open(p, "w").write(s.replace(old, new))
EOF
fi

# ---------------------------------------------------------------- 2. configuración y cron
mkdir -p "$CFGDIR"
[ -f "$CFGDIR/zipmount.cfg" ] || { cp "$PLUG/zipmount.cfg.default" "$CFGDIR/zipmount.cfg"; paso "creada zipmount.cfg"; }
printf '# zipmount: monta lo nuevo, rehace lo cambiado, quita lo borrado\n*/5 * * * * bash %s/scripts/zipmount.sh escanea >/dev/null 2>&1\n' \
	"$PLUG" > "$CFGDIR/zipmount.cron"
# update_cron solo lee los .cron de plugins ya registrados en /var/log/plugins: al instalar por
# primera vez aún no lo estamos, así que se repite en un minuto (y en cada arranque del array).
/usr/local/sbin/update_cron
echo /usr/local/sbin/update_cron | at now + 1 minute >/dev/null 2>&1

# ---------------------------------------------------------------- 3. instalación en caliente
if grep -q '^mdState="\?STARTED' /var/local/emhttp/var.ini 2>/dev/null; then
	paso "array en marcha: lanzo una pasada"
	setsid bash "$PLUG/scripts/zipmount.sh" escanea >/dev/null 2>&1 < /dev/null &
fi
paso "listo"
