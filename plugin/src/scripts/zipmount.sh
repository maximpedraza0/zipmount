#!/bin/bash
# zipmount.sh — monta comprimidos (zip, rar, 7z, tar…) como carpetas, p. ej. series para Plex.
# Parte del plugin zipmount para unRAID (/usr/local/emhttp/plugins/zipmount/scripts/).
#
#   zipmount.sh arranque   monta todo y arranca los contenedores elegidos (evento disks_mounted)
#   zipmount.sh escanea    una pasada: monta lo nuevo, rehace lo cambiado, quita lo borrado (cron)
#   zipmount.sh para [sin-contenedores]
#                          para los contenedores que usan las carpetas y desmonta todo (evento stopping_svcs)
#   zipmount.sh simula     dice qué haría «escanea», sin tocar nada
#   zipmount.sh nombre ZIP          dónde se montaría ZIP
#   zipmount.sh monta ZIP [PUNTO] [--encima]
#                          lo monta ya, sin esperar (lo usa comprime.py); --encima: aunque PUNTO no esté
#                          vacío (cambio sin hueco: el zip tapa la carpeta original)
#   zipmount.sh desmonta PUNTO
#   zipmount.sh excluye ZIP | incluye ZIP   no montar ZIP (fichero .ZIP.nomontar a su lado) / quitarlo
#   zipmount.sh quita-autoarranque CONTENEDOR
#   Para la web: lista, contenedores, cfg (texto tabulado, una línea por elemento)
#
# Reglas de nombres (CARPETAS_SERIES = raíces vigiladas):
#   Shows/My Show COMPLETE.zip     → Shows/My Show/      (se quitan las palabras y el sufijo del zip único)
#   Shows/My Show/My Show T1.zip   → Shows/My Show/T1/   (se quita el nombre de la carpeta padre)
#   Zips dentro del zip («My Show T1.zip») → subcarpeta «T1» (o «Season 1» con CARPETA_RENOMBRA).
# Recorrido: se entra en cada carpeta salvo si es el punto de montaje de un comprimido
# que está a su lado (o si ya está montada).
# Estado: «.NOMBRE.estado» junto al comprimido (dentro de la carpeta lo taparía el montaje).

set -u
shopt -s nullglob

CFG=${ZIPMOUNT_CFG:-/boot/config/plugins/zipmount/zipmount.cfg}

# ---- valores por defecto: los pisa zipmount.cfg ----
CARPETAS_SERIES=()          # raíces vigiladas
CARPETA_PROF=()             # por raíz (mismo índice); vacío = PROFUNDIDAD
CARPETA_PALABRAS=()         # por raíz; vacío = PALABRAS_QUITAR
CARPETA_RENOMBRA=()         # por raíz: carpetas de temporada anidadas, p. ej. 'Season {n}'; vacío = no
EXCLUIR=()                  # patrones (glob de bash) sobre la ruta completa del comprimido
MONTAJES_MANUALES=()        # 'ARCHIVO|PUNTO', fuera de las raíces vigiladas
CONTENEDORES_ARRANCAR=()    # se arrancan en este orden tras montar
PAUSA_CONTENEDORES=10       # s entre un contenedor y el siguiente
RATARMOUNT=/usr/local/zipmount/ratarmount/AppRun   # el plugin lo extrae a RAM en cada arranque
RATARMOUNT_RAM=''           # si RATARMOUNT está en disco: copia en RAM desde la que ejecutarlo
DIR_INDICES=/mnt/user/appdata/zipmount/indices
PALABRAS_QUITAR="COMPLETE"   # palabras que se quitan del nombre del comprimido para nombrar su carpeta
SUFIJO_UNICO=COMPLETE       # sufijo del zip único con todas las temporadas («My Show COMPLETE.zip»); siempre se quita
ESPERA_ESTABLE=120          # s sin cambios en el comprimido antes de montarlo
MAX_ESPERA_PLEX=600         # s que «arranque» espera a los montajes antes de arrancar los contenedores
VERIFICAR_CRC=no            # si: prueba completa (unzip -t…) antes del primer montaje; lento
PROFUNDIDAD=1               # comprimidos dentro de comprimidos: niveles a montar (0 = ninguno)
OPCIONES_FUSE=allow_other,ro  # allow_other: que Plex (otro usuario) lo vea
LOG=/var/log/zipmount.log
LOG_RATAR=/var/log/zipmount-ratarmount.log
DIR_RUN=/var/run/zipmount
AUTOARRANQUE=/var/lib/docker/unraid-autostart
# -----------------------------------------------------
[ -r "$CFG" ] && . "$CFG"

NOTIFY=/usr/local/emhttp/webGui/scripts/notify
SIMULA=0

# Mensajes (notificaciones y log) en el idioma de la webGUI de unRAID: castellano si locale=es_*, si no inglés
IDIOMA=${ZIPMOUNT_IDIOMA:-$(grep -q '^locale="es' /boot/config/plugins/dynamix/dynamix.cfg 2>/dev/null && echo es || echo en)}
declare -A MSJ=()
while IFS=$'\t' read -r k en es; do
	[[ -z $k || $k == \#* ]] && continue
	if [ "$IDIOMA" = es ] && [ -n "$es" ]; then MSJ[$k]=$es; else MSJ[$k]=$en; fi
done < "${ZIPMOUNT_MENSAJES:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../include/mensajes.tsv}"
t() { local k=$1; shift; printf -- "${MSJ[$k]:-$k}" "$@"; }   # t CLAVE [ARGS…]
RE_EXT='zip|rar|7z|tar|tgz|tbz2|txz|tzst|tar\.gz|tar\.bz2|tar\.xz|tar\.zst'
RE_TEMPORADA='(?:t|temporada|season|s|series)[ ._-]*0*(\d+)'
# opciones de la raíz en curso (las pone opciones_raiz / opciones_ruta)
PALABRAS_ACT=$PALABRAS_QUITAR PROF_ACT=$PROFUNDIDAD RENOMBRA_ACT=''

log() {
	printf '%s %s\n' "$(date '+%F %T')" "$*" >> "$LOG"
	if (( SIMULA )) || [ -t 1 ]; then printf '%s\n' "$*"; fi
}

# aviso NIVEL ASUNTO TEXTO [CLAVE] — notificación de unRAID; con CLAVE, solo una vez por arranque
aviso() {
	local nivel=$1 asunto=$2 texto=$3 clave=${4:-} f=
	[ -n "$clave" ] && f="$DIR_RUN/aviso.$(printf '%s' "$clave" | md5sum | cut -c1-16)"
	[ -n "$f" ] && [ -e "$f" ] && ! (( SIMULA )) && return   # ya avisado desde el último arranque
	log "[$nivel] $asunto: $texto"
	(( SIMULA )) && return
	[ -n "$f" ] && : > "$f"
	[ -x "$NOTIFY" ] && "$NOTIFY" -e zipmount -s "zipmount: $asunto" -d "$texto" -i "$nivel" >/dev/null 2>&1
}

hace() {   # ejecuta, o solo lo cuenta en modo simula
	if (( SIMULA )); then printf '  [simula] %s\n' "$*"; return 0; fi
	"$@"
}

# ---------------------------------------------------------------- opciones por raíz
opciones_raiz() {   # ÍNDICE
	local i=$1
	PALABRAS_ACT=${CARPETA_PALABRAS[$i]:-$PALABRAS_QUITAR}
	PROF_ACT=${CARPETA_PROF[$i]:-$PROFUNDIDAD}
	RENOMBRA_ACT=${CARPETA_RENOMBRA[$i]:-}
}

opciones_ruta() {   # RUTA → opciones de la raíz más honda que la contiene (o las globales)
	local r=$1 i mejor=-1 largo=0 c
	for i in "${!CARPETAS_SERIES[@]}"; do
		c=${CARPETAS_SERIES[$i]%/}
		if [[ $r == "$c"/* ]] && (( ${#c} > largo )); then mejor=$i; largo=${#c}; fi
	done
	if (( mejor >= 0 )); then opciones_raiz "$mejor"
	else PALABRAS_ACT=$PALABRAS_QUITAR PROF_ACT=$PROFUNDIDAD RENOMBRA_ACT=''; fi
}

# ---------------------------------------------------------------- nombres
# Extensión de comprimido reconocida (con su caja original); falla si no lo es.
# De los RAR por partes solo cuenta la primera (.part1.rar / .part01.rar).
ext_archivo() {
	local n=${1,,} e
	for e in .tar.gz .tar.bz2 .tar.xz .tar.zst .tgz .tbz2 .txz .tzst .tar .zip .rar .7z; do
		[[ $n == *"$e" ]] || continue
		if [[ $e == .rar && $n =~ \.part([0-9]+)\.rar$ ]]; then
			(( 10#${BASH_REMATCH[1]} == 1 )) || return 1
			e=".part${BASH_REMATCH[1]}.rar"
		fi
		printf '%s' "${1: -${#e}}"
		return 0
	done
	return 1
}

quita_palabras() {   # quita PALABRAS_ACT y SUFIJO_UNICO (sin distinguir mayúsculas); '_' cuenta como espacio
	local t out=() p q
	set -f
	for t in ${1//_/ }; do
		q=0
		for p in $PALABRAS_ACT $SUFIJO_UNICO; do [[ ${t^^} == "${p^^}" ]] && q=1 && break; done
		(( q )) || out+=("$t")
	done
	set +f
	printf '%s' "${out[*]}"
}

recorta() { local s=$1; s=${s#"${s%%[! ._-]*}"}; s=${s%"${s##*[! ._-]}"}; printf '%s' "$s"; }

# nombre_montaje FICHERO CARPETA_PADRE → nombre de la carpeta de montaje
nombre_montaje() {
	local b=${1##*/} padre=${2##*/} e limpio resto
	e=$(ext_archivo "$b"); b=${b%"$e"}
	limpio=$(recorta "$(quita_palabras "$b")")
	if [ -n "$padre" ] && [[ ${limpio,,} == "${padre,,}"[\ ._-]* ]]; then
		resto=$(recorta "${limpio:${#padre}}")
		[ -n "$resto" ] && limpio=$resto
	fi
	[ -n "$limpio" ] || limpio=$(recorta "$b")
	printf '%s' "$limpio"
}

excluido() {   # FICHERO — fichero .NOMBRE.nomontar a su lado, o patrón de EXCLUIR
	local f=$1 p
	[ -e "${f%/*}/.${f##*/}.nomontar" ] && return 0
	for p in "${EXCLUIR[@]}"; do [[ $f == $p ]] && return 0; done
	return 1
}

# ---------------------------------------------------------------- ratarmount
# Por /mnt/user cada import de Python pasa por shfs: montar un zip anidado tardaba 107 s, desde RAM 5 s.
# Copia ratarmount a RAM si falta o si se ha reinstalado (y no hay montajes usando la copia vieja).
RATAR_USO=$RATARMOUNT
prepara_ratarmount() {
	RATAR_USO=$RATARMOUNT
	(( SIMULA )) && return
	[ -n "$RATARMOUNT_RAM" ] || return
	local src=${RATARMOUNT%/*} ram=$RATARMOUNT_RAM sello
	sello=$(stat -c '%Y:%i' -- "$src" 2>/dev/null) || return
	if [ ! -x "$ram/AppRun" ] || [ "$(cat "$ram/.origen" 2>/dev/null)" != "$sello" ]; then
		if [ -x "$ram/AppRun" ] && pgrep -f -- "^[^ ]*$ram/" >/dev/null; then
			log "$(t ram_en_uso)"
		else
			log "$(t ram_copio "$ram")"
			rm -rf -- "$ram.tmp"; mkdir -p -- "${ram%/*}"
			if cp -a -- "$src" "$ram.tmp" && rm -rf -- "$ram" && mv -- "$ram.tmp" "$ram"; then
				printf '%s\n' "$sello" > "$ram/.origen"
			else
				rm -rf -- "$ram.tmp"
				aviso warning "$(t a_ram_t)" "$(t a_ram "$ram" "$src")" "ram"
				return
			fi
		fi
	fi
	RATAR_USO=$ram/AppRun
}

re_escapa() { printf '%s' "$1" | sed 's/[][\.*^$+?(){}|/]/\\&/g'; }

montado() { mountpoint -q -- "$1" 2>/dev/null; }
sano()    { timeout 20 ls -- "$1" >/dev/null 2>&1; }
vacia()   { [ -d "$1" ] && [ -z "$(ls -A -- "$1" 2>/dev/null)" ]; }

lee_estado() {
	E_archivo= E_tamano= E_mtime= E_verificado= E_creada=
	[ -f "$1" ] || return 1
	local k v
	while IFS='=' read -r k v; do
		case $k in
			archivo) E_archivo=$v ;; tamano) E_tamano=$v ;; mtime) E_mtime=$v ;;
			verificado) E_verificado=$v ;; creada) E_creada=$v ;;
		esac
	done < "$1"
}

escribe_estado() {   # FICHERO_ESTADO archivo tamano mtime verificado creada
	(( SIMULA )) && return
	# noclobber: se crea nuevo, sin seguir un enlace que alguien haya dejado con ese nombre
	rm -f -- "$1.tmp"
	( set -C; printf 'archivo=%s\ntamano=%s\nmtime=%s\nverificado=%s\ncreada=%s\n' "$2" "$3" "$4" "$5" "$6" > "$1.tmp" ) &&
		mv -fT -- "$1.tmp" "$1"
}

desmonta() {   # PUNTO — normal; si no puede, perezoso
	local mp=$1 i
	for i in 1 2 3; do
		hace fusermount3 -u -- "$mp" 2>/dev/null && return 0
		sleep 2
	done
	log "$(t desm_perezoso "$mp")"
	hace fusermount3 -uz -- "$mp"
}

# Desmonta PUNTO (si nadie lo usa), quita la carpeta si la creamos y borra el estado.
retira() {   # PUNTO FICHERO_ESTADO MOTIVO
	local mp=$1 est=$2 motivo=$3
	lee_estado "$est"
	if montado "$mp"; then
		if fuser -sm "$mp" 2>/dev/null; then
			aviso warning "$(t a_uso_t)" "$(t a_uso "$mp" "$motivo")" "uso:$mp:$motivo"
			return 1
		fi
		log "$(t retira "$motivo" "$mp")"
		desmonta "$mp"
	fi
	[ "$E_creada" = 1 ] && vacia "$mp" && hace rmdir -- "$mp"
	hace rm -f -- "$est"
}

# Comprueba el comprimido sin montarlo. Avisa si los vídeos van comprimidos (saltos lentos en Plex).
verifica() {
	local f=$1 e=${2,,}
	case $e in
		.zip)
			unzip -qql -- "$f" >/dev/null 2>&1 || { log "$(t v_indice)"; return 1; }
			local comp
			comp=$(zipinfo -- "$f" 2>/dev/null | awk '/^-/ && $6 != "stor" && $4 > 52428800 {n++} END {print n+0}')
			(( comp > 0 )) && aviso warning "$(t a_comp_t)" "$(t a_comp "$f" "$comp")" "comp:$f"
			if [ "$VERIFICAR_CRC" = si ]; then unzip -tq -- "$f" >/dev/null 2>&1 || { log "$(t v_falla 'unzip -t')"; return 1; }; fi ;;
		*.rar)
			unrar lb -- "$f" >/dev/null 2>&1 || { log "$(t v_lista unrar)"; return 1; }
			if [ "$VERIFICAR_CRC" = si ]; then unrar t -idq -- "$f" >/dev/null 2>&1 || { log "$(t v_falla 'unrar t')"; return 1; }; fi ;;
		.7z)
			7z l -- "$f" >/dev/null 2>&1 || { log "$(t v_lista 7z)"; return 1; }
			if [ "$VERIFICAR_CRC" = si ]; then 7z t -- "$f" >/dev/null 2>&1 || { log "$(t v_falla '7z t')"; return 1; }; fi ;;
		*)  : ;;   # tar y tar.*: la verificación es la propia creación del índice de ratarmount
	esac
	return 0
}

monta() {   # FICHERO PUNTO NOMBRE [rehacer_indice]
	local f=$1 mp=$2 nombre=$3 opts=() re rep
	local pre="^(.*/)?(?:$(re_escapa "$nombre")[ ._-]+)?"
	if [ -n "$RENOMBRA_ACT" ]; then
		# temporadas anidadas: «My Show T1.zip» → «Season 1» ({n} = número sin ceros)
		re="(?i)$pre$RE_TEMPORADA\.(?:$RE_EXT)\$"; rep="\\1${RENOMBRA_ACT//\{n\}/\\2}"
	else
		re="$pre([^/]+?)\.(?:$RE_EXT)\$"; rep='\1\2'
	fi
	[ "${4:-}" = rehacer ] && opts+=(--recreate-index)
	(( PROF_ACT > 0 )) && opts+=(--recursion-depth "$PROF_ACT" --recursive-extensions /archive
		--transform-recursive-mount-point "$re" "$rep")
	if (( SIMULA )); then printf '  [simula] ratarmount %s → %s\n' "${f##*/}" "$mp"; return 0; fi
	printf '\n== %s %s\n' "$(date '+%F %T')" "$f" >> "$LOG_RATAR"
	setsid "$RATAR_USO" --index-folders "$DIR_INDICES" -o "$OPCIONES_FUSE" "${opts[@]}" -- "$f" "$mp" \
		>> "$LOG_RATAR" 2>&1 < /dev/null || return 1
	montado "$mp" && sano "$mp" && ! vacia "$mp"
}

# ---------------------------------------------------------------- un comprimido
procesa() {   # FICHERO CARPETA NOMBRE
	local f=$1 dir=$2 n=$3 mp="$2/$3" est="$2/.$3.estado" e tam mt edad creada=0 rehacer=
	e=$(ext_archivo "${f##*/}")
	tam=$(stat -c %s -- "$f") mt=$(stat -c %Y -- "$f") || return
	edad=$(( $(date +%s) - mt ))
	lee_estado "$est"

	if montado "$mp"; then
		if [ "$E_archivo" = "${f##*/}" ] && [ "$E_tamano" = "$tam" ] && [ "$E_mtime" = "$mt" ]; then
			sano "$mp" && return
			log "$(t roto "$mp")"
			desmonta "$mp"
		elif (( edad < ESPERA_ESTABLE )); then
			log "$(t cambiando "$f")"; return
		elif fuser -sm "$mp" 2>/dev/null; then
			aviso warning "$(t a_cambiado_uso_t)" "$(t a_cambiado_uso "$f" "$mp")" "uso:$f:$mt"
			return
		else
			log "$(t cambiado "$f")"
			desmonta "$mp"; rehacer=rehacer
		fi
	fi

	if (( edad < ESPERA_ESTABLE )) || fuser -s "$f" 2>/dev/null; then
		log "$(t copiandose "$f")"; return
	fi
	if [ -e "$mp" ] && ! montado "$mp"; then
		if [ -L "$mp" ] || [ ! -d "$mp" ] || { ! vacia "$mp" && [ "${ENCIMA:-0}" != 1 ]; }; then
			aviso warning "$(t a_conflicto_t)" "$(t a_conflicto "$f" "$mp")" "conf:$mp"
			return
		fi
		[ "$E_creada" = 1 ] && creada=1
	fi
	if ! verifica "$f" "$e"; then
		aviso alert "$(t a_danado_t)" "$(t a_danado "$f")" "mal:$f:$tam:$mt"
		return
	fi
	raiz_montada "$mp" || { log "$(t sin_shares "$mp")"; return; }
	if [ ! -e "$mp" ]; then hace mkdir -p -- "$mp" || return; creada=1; fi
	log "$(t monto "$f" "$mp")"
	if monta "$f" "$mp" "$n" $rehacer; then
		escribe_estado "$est" "${f##*/}" "$tam" "$mt" "$([ "$VERIFICAR_CRC" = si ] && date +%s || echo lista)" "$creada"
		MONTADOS+=("${mp#/mnt/user/}")
	else
		aviso alert "$(t a_fallo_t)" "$(t a_fallo "$f" "$LOG_RATAR")" "fallo:$f:$tam:$mt"
		montado "$mp" && desmonta "$mp"
		[ "$creada" = 1 ] && vacia "$mp" && rmdir -- "$mp" 2>/dev/null
	fi
}

# ---------------------------------------------------------------- recorrido
# comprimidos borrados, renombrados o excluidos
limpia() {   # CARPETA
	local dir=$1 est n
	for est in "$dir"/.*.estado; do
		lee_estado "$est"
		n=${est##*/}; n=${n#.}; n=${n%.estado}
		if [ -z "$E_archivo" ] || [ ! -f "$dir/$E_archivo" ]; then
			retira "$dir/$n" "$est" "$(t m_desaparecido "${E_archivo:-?}")"
		elif excluido "$dir/$E_archivo"; then
			retira "$dir/$n" "$est" "$(t m_excluido "$E_archivo")"
		fi
	done
}

recorre() {   # CARPETA
	local dir=$1 f n d
	local -A puntos=()
	limpia "$dir"
	for f in "$dir"/*; do
		[ -f "$f" ] || continue
		[ -L "$f" ] && continue               # un enlace puede apuntar a un archivo de fuera de la carpeta
		[[ $f == *[[:cntrl:]]* ]] && continue # un salto de línea o tabulador falsearía «lista» y el .estado
		ext_archivo "${f##*/}" >/dev/null || continue
		excluido "$f" && continue
		n=$(nombre_montaje "$f" "$dir")
		if [ -n "${puntos[$n]:-}" ]; then
			aviso warning "$(t a_dup_t)" "$(t a_dup "$f" "${puntos[$n]}" "$dir/$n")" "dup:$dir/$n"
		fi
		puntos[$n]=$f
	done
	for n in "${!puntos[@]}"; do procesa "${puntos[$n]}" "$dir" "$n"; done
	for d in "$dir"/*/; do
		d=${d%/}; n=${d##*/}
		[[ $n == .* ]] && continue
		[ -L "$d" ] && continue   # un enlace puede llevar fuera de la carpeta vigilada
		[ -n "${puntos[$n]:-}" ] && continue
		montado "$d" && continue
		recorre "$d"
	done
}

# Montajes manuales: los de la lista se tratan como cualquier otro; los que ya no están en ella,
# se retiran (el registro de los montados vive en DIR_RUN/manuales).
manuales() {
	local m f p reg="$DIR_RUN/manuales" nuevos=()
	for m in "${MONTAJES_MANUALES[@]}"; do
		f=${m%%|*}; p=${m#*|}
		[ -n "$f" ] && [ -n "$p" ] || continue
		if [ ! -f "$f" ]; then aviso warning "$(t a_man_t)" "$(t a_man "$f")" "man:$f"; continue; fi
		opciones_ruta "$f"
		procesa "$f" "${p%/*}" "${p##*/}"
		nuevos+=("$p")
	done
	if [ -f "$reg" ]; then
		while IFS= read -r p; do
			[[ " ${nuevos[*]} " == *" $p "* ]] && continue
			retira "$p" "${p%/*}/.${p##*/}.estado" "$(t m_manual_quitado)"
		done < "$reg"
	fi
	(( SIMULA )) || printf '%s\n' "${nuevos[@]}" > "$reg"
}

# ¿Se puede tocar RUTA? Mientras el array está parado, arrancando o parando, /mnt/user (y /mnt/diskN,
# los pools…) son simples carpetas en RAM: crear algo ahí hace que unRAID se salte el montaje de las
# carpetas compartidas (shfs). Por eso NUNCA se crea nada bajo /mnt si no se cumplen las dos cosas:
#   1. el array arrancado del todo (fsState="Started"), salvo en /mnt/disks|remotes (Unassigned
#      Devices, que no dependen del array);
#   2. la raíz de la ruta montada de verdad: /mnt/X, o /mnt/disks|remotes/X. No basta con 1: el
#      17-dic-2026 unRAID dio el array por arrancado con /mnt/user sin montar.
# Fuera de /mnt: siempre sí.
raiz_montada() {
	local c
	IFS=/ read -r -a c <<< "$1"
	[ "${c[1]:-}" = mnt ] && [ -n "${c[2]:-}" ] || return 0
	case ${c[2]} in
		disks|remotes) [ -n "${c[3]:-}" ] && mountpoint -q "/mnt/${c[2]}/${c[3]}" ;;
		*) array_arrancado && mountpoint -q "/mnt/${c[2]}" ;;
	esac
}
array_arrancado() { grep -q '^fsState="\?Started"\?$' "${VAR_INI:-/var/local/emhttp/var.ini}" 2>/dev/null; }

escanea() {
	exec 9> "$DIR_RUN/lock"
	if ! flock -w 30 9; then log "$(t otra_pasada)"; return 0; fi
	prepara_ratarmount
	if [ ! -x "$RATAR_USO" ]; then
		aviso alert "$(t a_ratar_t)" "$(t a_ratar "$RATAR_USO")" "ratar"
		(( SIMULA )) || return 1
	fi
	MONTADOS=()
	if ! raiz_montada "$DIR_INDICES"; then   # array parado o arrancando: no tocar nada
		log "$(t sin_shares "$DIR_INDICES")"; flock -u 9; return 0
	fi
	local i
	for i in "${!CARPETAS_SERIES[@]}"; do
		opciones_raiz "$i"
		if ! raiz_montada "${CARPETAS_SERIES[$i]}"; then log "$(t sin_shares "${CARPETAS_SERIES[$i]}")"
		elif [ -d "${CARPETAS_SERIES[$i]}" ]; then recorre "${CARPETAS_SERIES[$i]%/}"
		else log "$(t no_existe "${CARPETAS_SERIES[$i]}")"; fi
	done
	manuales
	(( ${#MONTADOS[@]} )) && ! (( SIMULA )) &&
		aviso normal "$(t a_montados_t "${#MONTADOS[@]}")" "$(printf '%s; ' "${MONTADOS[@]}")"
	flock -u 9
}

# ---------------------------------------------------------------- contenedores
# Contenedores con algún volumen relacionado con las carpetas (raíces y montajes manuales):
# NOMBRE⇥en marcha(0/1)⇥autoarranque(0/1)⇥propagación(ok/no)⇥carpeta afectada
carpetas_y_manuales() {
	local m
	printf '%s\n' "${CARPETAS_SERIES[@]%/}"
	for m in "${MONTAJES_MANUALES[@]}"; do p=${m#*|}; printf '%s\n' "${p%/*}"; done
}

lista_contenedores() {
	local ids linea nombre corre volumenes v src prop c ok rel auto
	ids=$(docker ps -aq 2>/dev/null) || return
	[ -n "$ids" ] || return
	mapfile -t rutas < <(carpetas_y_manuales)
	docker inspect -f '{{.Name}}|{{.State.Running}}|{{range .Mounts}}{{.Source}}>{{.Propagation}};{{end}}' $ids 2>/dev/null |
	while IFS='|' read -r nombre corre volumenes; do
		nombre=${nombre#/}; rel= ok=1
		IFS=';' read -ra vs <<< "$volumenes"
		for v in "${vs[@]}"; do
			src=${v%>*}; prop=${v##*>}; src=${src%/}
			[ -n "$src" ] || continue
			for c in "${rutas[@]}"; do
				[ -n "$c" ] || continue
				if [[ $c == "$src" || $c == "$src"/* || $src == "$c"/* ]]; then
					rel=${rel:-$c}
					case $prop in rslave|slave|rshared|shared) ;; *) ok=0 ;; esac
				fi
			done
		done
		[ -n "$rel" ] || continue
		auto=0; awk '{print $1}' "$AUTOARRANQUE" 2>/dev/null | grep -qxF -- "$nombre" && auto=1
		printf '%s\t%s\t%s\t%s\t%s\n' "$nombre" "$([ "$corre" = true ] && echo 1 || echo 0)" "$auto" \
			"$([ "$ok" = 1 ] && echo ok || echo no)" "$rel"
	done
}

revisa_contenedores() {   # [LISTA] — la salida de lista_contenedores, si ya se tiene
	local nombre corre auto prop c lista=${1-$(lista_contenedores)}
	while IFS=$'\t' read -r nombre corre auto prop c; do
		[ -n "$nombre" ] || continue
		[ "$auto" = 1 ] && aviso warning "$(t a_auto_t "$nombre")" "$(t a_auto "$nombre" "$c")" "auto:$nombre"
		[ "$prop" = no ] && aviso warning "$(t a_prop_t "$nombre")" "$(t a_prop "$nombre" "$c")" "prop:$nombre"
	done <<< "$lista"
}

quita_autoarranque() {   # CONTENEDOR — lo mismo que el interruptor «Autostart» de la pestaña Docker
	local c=$1
	[ -f "$AUTOARRANQUE" ] || return 0
	cp -p "$AUTOARRANQUE" "$DIR_RUN/unraid-autostart.antes" 2>/dev/null
	awk -v c="$c" '$1 != c' "$AUTOARRANQUE" > "$AUTOARRANQUE.tmp" && cat "$AUTOARRANQUE.tmp" > "$AUTOARRANQUE"
	rm -f "$AUTOARRANQUE.tmp"
	log "$(t auto_quitado "$c")"
}

arranque() {
	local i pid c n resto lista t0 primero=1
	for i in $(seq 60); do docker info >/dev/null 2>&1 && break; sleep 5; done
	log "$(t arranque)"
	t0=$(date +%s)
	# Las carpetas compartidas deben estar montadas: si no, los contenedores verían carpetas vacías.
	local r ok rs=("$DIR_INDICES" "${CARPETAS_SERIES[@]}")
	for (( i = 0; i < MAX_ESPERA_PLEX; i += 2 )); do
		ok=1
		for r in "${rs[@]}"; do raiz_montada "$r" || { ok=0; break; }; done
		(( ok )) && break
		sleep 2
	done
	for r in "${rs[@]}"; do
		raiz_montada "$r" && continue
		aviso alert "$(t a_sin_shares_t)" "$(t a_sin_shares "$r")"
		return 1
	done
	escanea & pid=$!
	for (( i = 0; i < MAX_ESPERA_PLEX; i++ )); do kill -0 $pid 2>/dev/null || break; sleep 1; done
	kill -0 $pid 2>/dev/null &&
		aviso warning "$(t a_lento_t)" "$(t a_lento "$MAX_ESPERA_PLEX")" "lento"
	log "$(t montajes_listos $(( $(date +%s) - t0 )))"
	# Una sola consulta a Docker (en pleno arranque va muy cargado). Orden: el guardado (incluye los
	# añadidos a mano) y luego los que usan las carpetas y no están en él. Primero se arrancan; los
	# avisos (autoarranque, Slave) no corren prisa y van después.
	t0=$(date +%s)
	lista=$(lista_contenedores)
	local orden=("${CONTENEDORES_ARRANCAR[@]}")
	while IFS=$'\t' read -r n resto; do
		[ -n "$n" ] && [[ " ${orden[*]} " != *" $n "* ]] && orden+=("$n")
	done <<< "$lista"
	log "$(t cont_consultados $(( $(date +%s) - t0 )))"
	for c in "${orden[@]}"; do
		[ "$(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null)" = true ] && continue
		(( primero )) || sleep "$PAUSA_CONTENEDORES"
		primero=0
		log "$(t arranco "$c")"
		docker start "$c" >/dev/null || aviso alert "$(t a_no_arranca_t "$c")" "$(t a_no_arranca "$c")"
	done
	revisa_contenedores "$lista"
	wait $pid
	rm -f "$DIR_RUN/parando"
	lanza_cola
	log "$(t arranque_fin)"
}

# nuestros montajes, sacados de /proc/mounts (rutas con \040 → espacio)
nuestros_montajes() {
	# Solo los montajes de ratarmount que hace zipmount (nunca fuse.shfs de /mnt/user ni otros FUSE):
	# los de una carpeta vigilada están DENTRO de ella; los manuales, exactamente en su punto.
	local src mp fs resto c m ok
	local -a carp=() man=()
	for c in "${CARPETAS_SERIES[@]}"; do [ -n "$c" ] && carp+=("${c%/}"); done
	for m in "${MONTAJES_MANUALES[@]}"; do man+=("${m#*|}"); done
	while read -r src mp fs resto; do
		[ "$fs" = fuse ] || continue
		[[ $src == FuseMount || $src == *ratarmount* ]] || continue
		# \ooo de /proc/mounts → \0ooo para %b (si no, «\0400» de «Serie 0» se lee como \0400 = NUL)
		mp=$(printf '%b' "${mp//\\/\\0}"); ok=0
		for c in "${carp[@]}"; do [[ $mp == "$c"/* ]] && { ok=1; break; }; done
		(( ok )) || for c in "${man[@]}"; do [ "$mp" = "${c%/}" ] && { ok=1; break; }; done
		(( ok )) && printf '%s\n' "$mp"
	done < /proc/mounts | sort -ru   # los más hondos primero
}

# Corta la compresión en curso (si la hay) y espera a que comprime.py borre su parcial.
# Con «parando», cola.sh deja el trabajo en la cola para retomarlo al volver a arrancar.
corta_compresion() {
	local pid i
	pid=$(cat "$DIR_RUN/trabajo.pid" 2>/dev/null) || return 0
	kill -0 "$pid" 2>/dev/null || return 0
	: > "$DIR_RUN/parando"
	log "$(t corto_compresion "$(cat "$DIR_RUN/trabajo.actual" 2>/dev/null)")"
	kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid"
	for i in $(seq 60); do kill -0 "$pid" 2>/dev/null || return 0; sleep 1; done
	log "$(t compresion_mato)"
	kill -KILL -- "-$pid" 2>/dev/null
}

lanza_cola() {
	local t=(/boot/config/plugins/zipmount/cola/*.trabajo)   # con nullglob: vacío si no hay ninguno
	(( ${#t[@]} )) || return 0
	log "$(t cola_retomo)"
	setsid bash "${0%/*}/cola.sh" >/dev/null 2>&1 < /dev/null &
}

para() {   # [sin-contenedores]
	log "$(t parada)"
	corta_compresion
	local mp nombre corre resto parar=() c
	if [ "${1:-}" != sin-contenedores ]; then
		# primero los arrancados por zipmount, en orden inverso; luego el resto de los que usan las carpetas
		for (( i = ${#CONTENEDORES_ARRANCAR[@]} - 1; i >= 0; i-- )); do parar+=("${CONTENEDORES_ARRANCAR[$i]}"); done
		while IFS=$'\t' read -r nombre corre resto; do parar+=("$nombre"); done < <(lista_contenedores)
		for c in "${parar[@]}"; do
			[ "$(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null)" = true ] || continue
			log "$(t paro "$c")"; docker stop -t 30 "$c" >/dev/null
		done
	fi
	nuestros_montajes | while IFS= read -r mp; do log "$(t desmonto "$mp")"; desmonta "$mp"; done
	sleep 2
	if [ "${1:-}" != sin-contenedores ]; then
		pkill -f -- '^[^ ]*zipmount/ratarmount/' 2>/dev/null && log "$(t quedaban)"
	fi
	rm -f "$DIR_RUN/manuales"
	log "$(t parada_fin)"
}

# ---------------------------------------------------------------- para la web
# Un comprimido por línea: archivo⇥punto⇥estado⇥tamaño⇥origen (auto|manual)
# estado: montado | pendiente | parado (tuvo estado, no está montado) | conflicto | excluido
estado_de() {   # FICHERO PUNTO
	local f=$1 mp=$2
	if excluido "$f"; then montado "$mp" && echo montado || echo excluido
	elif montado "$mp"; then echo montado
	elif [ -e "$mp" ] && ! vacia "$mp"; then echo conflicto
	elif [ -f "${mp%/*}/.${mp##*/}.estado" ]; then echo parado
	else echo pendiente; fi
}

lista() {
	local i c f d n mp m p
	for i in "${!CARPETAS_SERIES[@]}"; do
		c=${CARPETAS_SERIES[$i]%/}
		[ -d "$c" ] || continue
		opciones_raiz "$i"
		while IFS= read -r -d '' f; do
			[[ $f == *[[:cntrl:]]* ]] && continue   # rompería el texto tabulado que lee la web
			ext_archivo "${f##*/}" >/dev/null || continue
			d=${f%/*}; n=$(nombre_montaje "$f" "$d"); mp="$d/$n"
			printf '%s\t%s\t%s\t%s\tauto\n' "$f" "$mp" "$(estado_de "$f" "$mp")" "$(stat -c %s -- "$f")"
		done < <(find "$c" -xdev -type f ! -name '.*' -print0 2>/dev/null)
	done
	for m in "${MONTAJES_MANUALES[@]}"; do
		f=${m%%|*}; p=${m#*|}
		printf '%s\t%s\t%s\t%s\tmanual\n' "$f" "$p" "$( [ -f "$f" ] && estado_de "$f" "$p" || echo falta)" \
			"$(stat -c %s -- "$f" 2>/dev/null || echo 0)"
	done
}

muestra_cfg() {
	local v i a
	for v in RATARMOUNT DIR_INDICES PALABRAS_QUITAR SUFIJO_UNICO ESPERA_ESTABLE MAX_ESPERA_PLEX VERIFICAR_CRC \
	         PROFUNDIDAD OPCIONES_FUSE LOG PAUSA_CONTENEDORES; do
		printf '%s=%s\n' "$v" "${!v}"
	done
	for i in "${!CARPETAS_SERIES[@]}"; do
		printf 'CARPETAS_SERIES[%d]=%s\n' "$i" "${CARPETAS_SERIES[$i]}"
		printf 'CARPETA_PROF[%d]=%s\n' "$i" "${CARPETA_PROF[$i]:-}"
		printf 'CARPETA_PALABRAS[%d]=%s\n' "$i" "${CARPETA_PALABRAS[$i]:-}"
		printf 'CARPETA_RENOMBRA[%d]=%s\n' "$i" "${CARPETA_RENOMBRA[$i]:-}"
	done
	for a in EXCLUIR MONTAJES_MANUALES CONTENEDORES_ARRANCAR; do
		local -n arr=$a
		for i in "${!arr[@]}"; do printf '%s[%d]=%s\n' "$a" "$i" "${arr[$i]}"; done
		unset -n arr
	done
}

# ---------------------------------------------------------------- órdenes sueltas
# monta ZIP [PUNTO] — monta ya un comprimido (sin esperar a que esté «estable»); para comprime.py
monta_ya() {
	local f d n
	f=$(realpath -e -- "$1") || { t e_no_existe "$1" >&2; echo >&2; return 1; }
	opciones_ruta "$f"
	d=${f%/*}; n=$(nombre_montaje "$f" "$d")
	if [ -n "${2:-}" ] && [ "$(realpath -m -- "$2")" != "$d/$n" ]; then
		t e_se_montaria "$d/$n" "$2" >&2; echo >&2; return 1
	fi
	excluido "$f" && { t e_excluido "$f" >&2; echo >&2; return 1; }
	exec 9> "$DIR_RUN/lock"; flock -w 600 9 || { t e_otra_pasada >&2; echo >&2; return 1; }
	prepara_ratarmount
	MONTADOS=()
	ESPERA_ESTABLE=0 ENCIMA=${3:+1} procesa "$f" "$d" "$n"
	flock -u 9
	montado "$d/$n" && sano "$d/$n"
}

marca_exclusion() {   # excluye|incluye ZIP
	local f x
	f=$(realpath -e -- "$2") || { t e_no_existe "$2" >&2; echo >&2; return 1; }
	x="${f%/*}/.${f##*/}.nomontar"
	if [ "$1" = excluye ]; then
		if [ -L "$x" ] || [ ! -f "$x" ]; then rm -f -- "$x"; ( set -C; : > "$x" ) || return 1; fi
		log "$(t excluido "$f")"
	else rm -f -- "$x"; log "$(t incluido "$f")"; fi
}

case ${1:-} in simula|nombre|lista|cfg|contenedores) ;; *)
	mkdir -p "$DIR_RUN" 2>/dev/null
	raiz_montada "$DIR_INDICES" && mkdir -p "$DIR_INDICES" 2>/dev/null ;; esac

case ${1:-} in
	nombre)   f=$(realpath -m -- "${2:?falta el comprimido}"); opciones_ruta "$f"
	          printf '%s/%s\n' "${f%/*}" "$(nombre_montaje "$f" "${f%/*}")" ;;
	monta)    if [ "${4:-}" = --encima ]; then monta_ya "${2:?falta el comprimido}" "${3:?falta el punto}" encima
	          else monta_ya "${2:?falta el comprimido}" "${3:-}"; fi ;;
	desmonta) montado "${2:?falta la carpeta}" && desmonta "$(realpath -m -- "$2")" ;;
	excluye|incluye) marca_exclusion "$1" "${2:?falta el comprimido}" ;;
	quita-autoarranque) quita_autoarranque "${2:?falta el contenedor}" ;;
	arranque) arranque ;;
	escanea)  escanea ;;
	simula)   SIMULA=1; LOG=/dev/null; escanea ;;
	para)     para "${2:-}" ;;
	lista)    lista ;;
	contenedores) lista_contenedores ;;
	cfg)      muestra_cfg ;;
	*) sed -n '2,15p' "$0"; exit 2 ;;
esac
