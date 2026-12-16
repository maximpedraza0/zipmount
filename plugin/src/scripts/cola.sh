#!/bin/bash
# cola.sh — ejecuta de uno en uno los trabajos de compresión pendientes (un solo proceso a la vez).
#
# Cada trabajo es un fichero COLA/AAAAMMDD-HHMMSS-NNNN.trabajo con líneas clave=valor:
#   serie=/mnt/user/…/Serie   formato=temporadas|completa   verificar=si|no   borrar=si|no
# Al terminar se borra y se apunta en COLA/historial.tsv. Si lo corta la parada del array
# (zipmount.sh para crea DIR_RUN/parando), se queda en la cola y se retoma al volver a arrancar:
# comprime.py se salta los zips que ya existen.
set -u
PLUG=/usr/local/emhttp/plugins/zipmount
COLA=${ZIPMOUNT_COLA:-/boot/config/plugins/zipmount/cola}
DIR_RUN=${ZIPMOUNT_RUN:-/var/run/zipmount}
PY=${ZIPMOUNT_PY:-/usr/local/zipmount/ratarmount/opt/python3.14/bin/python3.14}
ZM=${ZIPMOUNT_SH:-$PLUG/scripts/zipmount.sh}
LOGC=${ZIPMOUNT_LOGC:-/var/log/zipmount-comprime.log}
NOTIFY=/usr/local/emhttp/webGui/scripts/notify

mkdir -p "$COLA" "$DIR_RUN"
exec 8> "$DIR_RUN/cola.lock"
flock -n 8 || exit 0          # ya hay una cola en marcha

aviso() { [ -x "$NOTIFY" ] && "$NOTIFY" -e zipmount -s "zipmount: $1" -d "$2" -i "$3" >/dev/null 2>&1; }
# Mensajes en el idioma de la webGUI (mismo fichero que zipmount.sh y comprime.py)
IDIOMA=${ZIPMOUNT_IDIOMA:-$(grep -q '^locale="es' /boot/config/plugins/dynamix/dynamix.cfg 2>/dev/null && echo es || echo en)}
declare -A MSJ=()
while IFS=$'\t' read -r k en es; do
	[[ -z $k || $k == \#* ]] && continue
	if [ "$IDIOMA" = es ] && [ -n "$es" ]; then MSJ[$k]=$es; else MSJ[$k]=$en; fi
done < "${ZIPMOUNT_MENSAJES:-$PLUG/include/mensajes.tsv}"
msj() { local k=$1; shift; printf -- "${MSJ[$k]:-$k}" "$@"; }
valor() { sed -n "s/^$1=//p" "$2" | head -1; }

while :; do
	[ -e "$DIR_RUN/parando" ] && break
	t=$(ls "$COLA"/*.trabajo 2>/dev/null | sort | head -1)
	[ -n "$t" ] || break
	id=${t##*/}; id=${id%.trabajo}
	serie=$(valor serie "$t"); formato=$(valor formato "$t")
	args=(--formato "${formato:-temporadas}" --progreso "$DIR_RUN/trabajo.json" --zipmount "$ZM")
	[ "$(valor verificar "$t")" = no ] && args+=(--sin-verificar)
	[ "$(valor borrar "$t")" = si ] && args+=(--borrar-originales)

	printf '%s\n' "$id" > "$DIR_RUN/trabajo.actual"
	rm -f "$DIR_RUN/trabajo.json"
	printf '\n===== %s  %s  (%s)\n' "$(date '+%F %T')" "$serie" "${args[*]}" >> "$LOGC"
	inicio=$(date +%s)
	# Grupo de procesos propio: «cancelar» manda la señal a todo el grupo.
	setsid "$PY" "$PLUG/scripts/comprime.py" "${args[@]}" -- "$serie" >> "$LOGC" 2>&1 < /dev/null &
	pid=$!
	printf '%s\n' "$pid" > "$DIR_RUN/trabajo.pid"
	wait "$pid"; rc=$?
	rm -f "$DIR_RUN/trabajo.pid"

	case $rc in
		0)   res=hecho ;;
		3)   res=sin_espacio ;;
		130) res=cancelado ;;
		*)   res=error ;;
	esac
	if [ "$res" = cancelado ] && [ -e "$DIR_RUN/parando" ]; then
		printf '%s\n' "$(msj c_interrumpido)" >> "$LOGC"
		break
	fi
	rm -f -- "$t"
	printf '%s\t%s\t%s\t%s\t%s\n' "$(date +%s)" "$serie" "${formato:-temporadas}" "$res" "$(( $(date +%s) - inicio ))" \
		>> "$COLA/historial.tsv"
	tail -n 30 "$COLA/historial.tsv" > "$COLA/historial.tsv.tmp" && mv -f "$COLA/historial.tsv.tmp" "$COLA/historial.tsv"
	case $res in
		hecho)       aviso "$(msj c_hecho_t "${serie##*/}")" "$serie" normal ;;
		cancelado)   : ;;
		sin_espacio) aviso "$(msj c_sin_espacio_t "${serie##*/}")" "$(msj c_sin_espacio "$LOGC")" warning ;;
		*)           aviso "$(msj c_error_t "${serie##*/}")" "$(msj c_ver "$LOGC")" alert ;;
	esac
done
rm -f "$DIR_RUN/trabajo.actual"
