<?PHP
/* comun.php — utilidades compartidas por las páginas y los manejadores de zipmount. */

define('ZM_PLUG',   '/usr/local/emhttp/plugins/zipmount');
define('ZM_SCRIPT', ZM_PLUG . '/scripts/zipmount.sh');
define('ZM_CFG',    '/boot/config/plugins/zipmount/zipmount.cfg');
define('ZM_COLA',   '/boot/config/plugins/zipmount/cola');
define('ZM_RUN',    '/var/run/zipmount');
define('ZM_PY',     '/usr/local/zipmount/ratarmount/opt/python3.14/bin/python3.14');   // Python real (no el envoltorio)
define('ZM_LOGC',   '/var/log/zipmount-comprime.log');

/* Claves de zipmount.cfg que gestiona la web; cualquier otra línea del fichero se conserva. */
const ZM_LISTAS  = ['CARPETAS_SERIES', 'CARPETA_PROF', 'CARPETA_PALABRAS', 'CARPETA_RENOMBRA',
                    'EXCLUIR', 'MONTAJES_MANUALES', 'CONTENEDORES_ARRANCAR'];
const ZM_SIMPLES = ['PALABRAS_QUITAR', 'SUFIJO_UNICO', 'ESPERA_ESTABLE', 'MAX_ESPERA_PLEX', 'VERIFICAR_CRC',
                    'PROFUNDIDAD', 'PAUSA_CONTENEDORES'];

/* ---------------------------------------------------------------- idioma
 * Inglés por defecto; castellano si la webGUI está en español ($locale lo pone Translations.php). */
function zm_idioma() {
	$l = $GLOBALS['locale'] ?? ($_SESSION['locale'] ?? '');
	return (strncmp($l, 'es', 2) === 0) ? 'es' : 'en';
}

function zm($clave) {
	static $t = null;
	if ($t === null) $t = require ZM_PLUG . '/include/textos.php';
	$i = zm_idioma();
	$s = $t[$clave][$i] ?? $t[$clave]['en'] ?? $clave;
	$args = array_slice(func_get_args(), 1);
	return $args ? vsprintf($s, $args) : $s;
}

/* Para meter un valor JS dentro de un atributo HTML (onclick='…'): sin comillas ni < > & literales */
function zm_js($v) { return json_encode($v, JSON_HEX_APOS | JSON_HEX_QUOT | JSON_HEX_TAG | JSON_HEX_AMP | JSON_UNESCAPED_UNICODE); }

/* Argumento para la shell entre comillas simples. NO usar escapeshellarg(): con el locale C de unRAID
 * borra los caracteres no ASCII («Canción de otoño» → «Cancin de otoo»). Esto respeta los bytes. */
function zm_arg($v) { return "'" . str_replace("'", "'\\''", (string)$v) . "'"; }

/* Icono (?) con ayuda al pasar el ratón; zm_titulo() para ponerla en un botón */
function zm_tip($clave) { return ' <i class="fa fa-question-circle zm-tip" title="' . zm_h(zm($clave)) . '"></i>'; }
function zm_titulo($clave) { return ' title="' . zm_h(zm($clave)) . '"'; }

function zm_h($s) { return htmlspecialchars((string)$s, ENT_QUOTES, 'UTF-8'); }

function zm_sh($orden) {   // ejecuta zipmount.sh con argumentos ya escapados
	return (string)shell_exec('bash ' . zm_arg(ZM_SCRIPT) . " $orden 2>/dev/null");
}

/* ---------------------------------------------------------------- datos
 * La configuración se lee a través de bash (zipmount.sh cfg): así la web la entiende igual que el
 * script, con sus valores por defecto, sin reimplementar la sintaxis de bash en PHP. */
function zm_cfg() {
	$cfg = array_fill_keys(ZM_LISTAS, []);
	foreach (explode("\n", zm_sh('cfg')) as $l) {
		if (!preg_match('/^([A-Z_]+)(?:\[(\d+)\])?=(.*)$/', $l, $m)) continue;
		if ($m[2] !== '') $cfg[$m[1]][(int)$m[2]] = $m[3]; else $cfg[$m[1]] = $m[3];
	}
	foreach (ZM_LISTAS as $k) ksort($cfg[$k]);
	return $cfg;
}

/* [['archivo','punto','estado','tamano','origen'], …] */
function zm_lista() {
	$res = [];
	foreach (explode("\n", zm_sh('lista')) as $l) {
		$c = explode("\t", $l);
		if (count($c) === 5) $res[] = ['archivo' => $c[0], 'punto' => $c[1], 'estado' => $c[2],
		                               'tamano' => (float)$c[3], 'origen' => $c[4]];
	}
	usort($res, fn($a, $b) => ($a['origen'] <=> $b['origen']) ?: strnatcasecmp($a['archivo'], $b['archivo']));
	return $res;
}

/* Contenedores que usan las carpetas: [['nombre','corre','auto','prop','carpeta'], …] */
function zm_contenedores() {
	$res = [];
	foreach (explode("\n", zm_sh('contenedores')) as $l) {
		$c = explode("\t", $l);
		if (count($c) === 5) $res[$c[0]] = ['nombre' => $c[0], 'corre' => $c[1] === '1', 'auto' => $c[2] === '1',
		                                    'prop' => $c[3] === 'ok', 'carpeta' => $c[4]];
	}
	return $res;
}

/* Orden en que zipmount arranca los contenedores: el guardado (incluye los añadidos a mano) y,
 * al final, los que usan las carpetas y aún no están en él. Igual que hace zipmount.sh. */
function zm_orden_arranque($cfg, $usan) {
	return array_values(array_unique(array_merge(array_values($cfg['CONTENEDORES_ARRANCAR']), array_keys($usan))));
}

/* Todos los contenedores (para poder elegir también uno que aún no usa las carpetas) */
function zm_todos_contenedores() {
	$n = array_filter(explode("\n", (string)shell_exec("docker ps -a --format '{{.Names}}' 2>/dev/null")));
	sort($n, SORT_NATURAL | SORT_FLAG_CASE);
	return $n;
}

function zm_tamano($b) {
	foreach (['B', 'KB', 'MB', 'GB', 'TB'] as $u) {
		if ($b < 1024 || $u === 'TB') return ($u === 'B') ? "$b B" : sprintf('%.1f %s', $b, $u);
		$b /= 1024;
	}
}

/* ¿Está RUTA dentro de alguna carpeta vigilada o es un montaje manual? (para validar los POST) */
function zm_dentro($ruta, $cfg) {
	$r = realpath(dirname($ruta));
	if ($r === false) return false;
	foreach ($cfg['CARPETAS_SERIES'] as $c) {
		$c = rtrim(realpath($c) ?: $c, '/');
		if ($r === $c || strncmp($r . '/', $c . '/', strlen($c) + 1) === 0) return true;
	}
	foreach ($cfg['MONTAJES_MANUALES'] as $m) {
		[$f, $p] = array_pad(explode('|', $m, 2), 2, '');
		if ($ruta === $f || $ruta === $p) return true;
	}
	return false;
}

/* ---------------------------------------------------------------- escritura de zipmount.cfg */
function zm_bash($v) { return "'" . str_replace("'", "'\\''", (string)$v) . "'"; }

/* $v: valores de las claves gestionadas (las que falten se toman de la configuración actual). */
function zm_escribe_cfg($v) {
	$act = zm_cfg();
	foreach (array_merge(ZM_LISTAS, ZM_SIMPLES) as $k) if (!array_key_exists($k, $v)) $v[$k] = $act[$k] ?? '';
	$gestionadas = array_merge(ZM_LISTAS, ZM_SIMPLES);
	$otras = [];
	foreach (@file(ZM_CFG, FILE_IGNORE_NEW_LINES) ?: [] as $l) {
		if (preg_match('/^\s*([A-Z_]+)(\[\d*\])?=/', $l, $m) && in_array($m[1], $gestionadas, true)) continue;
		if (preg_match('/^\s*#/', $l) || trim($l) === '') continue;   // los comentarios se regeneran
		$otras[] = $l;
	}
	$o = "# zipmount.cfg — lo escribe la web del plugin (se lee con «source» desde bash)\n";
	foreach (ZM_LISTAS as $k) $o .= "$k=(" . implode(' ', array_map('zm_bash', array_values($v[$k]))) . ")\n";
	foreach (ZM_SIMPLES as $k) $o .= "$k=" . zm_bash($v[$k]) . "\n";
	if ($otras) $o .= "# otras opciones (no las gestiona la web)\n" . implode("\n", $otras) . "\n";
	@mkdir(dirname(ZM_CFG), 0755, true);
	if (is_file(ZM_CFG)) copy(ZM_CFG, ZM_CFG . '.anterior');
	file_put_contents(ZM_CFG . '.tmp', $o);
	return rename(ZM_CFG . '.tmp', ZM_CFG);
}

function zm_json($ok, $msg, $extra = []) {
	header('Content-Type: application/json; charset=utf-8');
	echo json_encode(['ok' => $ok, 'msg' => $msg] + $extra);
	exit;
}

/* ---------------------------------------------------------------- compresión */
function zm_comprime($args, $con_log = true) {   // ejecuta comprime.py; devuelve [código, salida]
	exec(zm_arg(ZM_PY) . ' ' . zm_arg(ZM_PLUG . '/scripts/comprime.py') . " $args " . ($con_log ? '2>&1' : '2>/dev/null'), $out, $rc);
	return [$rc, implode("\n", $out)];
}

/* Series que se pueden comprimir: subcarpetas directas de las carpetas vigiladas (no montadas) */
/* Puntos de montaje actuales (de /proc/self/mounts, con los \040 y demás escapes deshechos) */
function zm_montajes() {
	$m = [];
	foreach (@file('/proc/self/mounts', FILE_IGNORE_NEW_LINES) ?: [] as $l) {
		$c = explode(' ', $l);
		if (isset($c[1])) $m[preg_replace_callback('/\\\\([0-7]{3})/', fn($x) => chr(octdec($x[1])), $c[1])] = true;
	}
	return $m;
}

/* Carpetas que se pueden comprimir: [ruta => etiqueta]. Fuera las que ya son un zip único (la carpeta
 * entera es un montaje); a las que tienen temporadas en zip se les añade cuántas. */
function zm_candidatas($cfg) {
	$mnt = zm_montajes();
	$res = [];
	foreach ($cfg['CARPETAS_SERIES'] as $c) {
		foreach (glob(rtrim($c, '/') . '/*', GLOB_ONLYDIR) ?: [] as $d) {
			if (basename($d)[0] === '.' || isset($mnt[$d])) continue;
			$sub = array_filter(glob($d . '/*', GLOB_ONLYDIR) ?: [], fn($x) => basename($x)[0] !== '.');
			$zip = count(array_filter($sub, fn($x) => isset($mnt[$x])));
			$et  = zm_rel_raiz($d, $cfg);
			if ($zip) $et .= '  (' . ($zip === count($sub) ? zm('co_atajo_todas') : zm('co_atajo_n', $zip, count($sub))) . ')';
			$res[$d] = $et;
		}
	}
	uksort($res, 'strnatcasecmp');
	return $res;
}

function zm_lee_trabajo($f) {
	$t = [];
	foreach (@file($f, FILE_IGNORE_NEW_LINES) ?: [] as $l) if (preg_match('/^(\w+)=(.*)$/', $l, $m)) $t[$m[1]] = $m[2];
	$t['id'] = basename($f, '.trabajo');   // al final: una línea «id=» del fichero no lo cambia
	return $t;
}

/* Estado de la cola: trabajo en curso (+ progreso), pendientes e historial (lo más reciente primero) */
function zm_estado_cola() {
	$actual = trim((string)@file_get_contents(ZM_RUN . '/trabajo.actual'));
	$pid    = trim((string)@file_get_contents(ZM_RUN . '/trabajo.pid'));
	$vivo   = $pid !== '' && file_exists("/proc/$pid");
	$pend   = [];
	foreach (glob(ZM_COLA . '/*.trabajo') ?: [] as $f) $pend[] = zm_lee_trabajo($f);
	usort($pend, fn($a, $b) => strcmp($a['id'], $b['id']));
	$hist = [];
	foreach (array_reverse(@file(ZM_COLA . '/historial.tsv', FILE_IGNORE_NEW_LINES) ?: []) as $l) {
		$c = explode("\t", $l);
		if (count($c) === 5) $hist[] = ['fin' => (int)$c[0], 'serie' => $c[1], 'formato' => $c[2], 'res' => $c[3], 'dur' => (int)$c[4]];
	}
	$prog = $vivo ? json_decode((string)@file_get_contents(ZM_RUN . '/trabajo.json'), true) : null;
	return ['actual' => $vivo ? $actual : '', 'progreso' => $prog, 'pendientes' => $pend, 'historial' => array_slice($hist, 0, 10)];
}

/* Ruta relativa a la carpeta vigilada que la contiene (para mostrar) */
function zm_rel_raiz($ruta, $cfg) {
	foreach ($cfg['CARPETAS_SERIES'] as $c) {
		$c = rtrim($c, '/');
		if (strpos($ruta, "$c/") === 0) return basename($c) . '/' . substr($ruta, strlen($c) + 1);
	}
	return $ruta;
}

/* Carpeta existente bajo /mnt/ (sin ser /mnt/X a secas), normalizada; null si no vale. */
function zm_carpeta_mnt($ruta) {
	$r = realpath(rtrim(trim((string)$ruta), '/'));
	if ($r === false || !is_dir($r) || !preg_match('#^/mnt/[^/]+/.+#', $r)) return null;
	if (preg_match('/[\x00-\x1f\x7f]/', $r)) return null;   // un salto de línea añadiría campos al trabajo
	return $r;
}

/* Explorador de ficheros de la webGUI (el de las rutas de Docker) */
function zm_explorador() {
	return '<link type="text/css" rel="stylesheet" href="/webGui/styles/jquery.filetree.css">'
	     . '<script src="/webGui/javascript/jquery.filetree.js" charset="utf-8"></script>';
}

