#!/bin/bash
# quita.sh — lo ejecuta el .plg al desinstalar: desmonta todo y quita cron y RAM.
# Conserva en el USB zipmount.cfg, el AppImage y los ficheros .estado (por si se reinstala).
PLUG=/usr/local/emhttp/plugins/zipmount
CFGDIR=/boot/config/plugins/zipmount
echo "[zipmount] desmontando"
# «para» también detiene los contenedores que usan los montajes: sin zipmount no se arrancarían solos.
bash "$PLUG/scripts/zipmount.sh" para
rm -f "$CFGDIR/zipmount.cron"; /usr/local/sbin/update_cron
rm -rf /usr/local/zipmount
echo "[zipmount] quitado. OJO: si quitaste el autoarranque a Plex (u otros), vuelve a ponérselo en la pestaña Docker."
