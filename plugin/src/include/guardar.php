<?PHP
/* guardar.php — guarda una pestaña (POST «seccion» + csrf_token) en zipmount.cfg. Responde JSON.
 * Cada pestaña solo envía y cambia sus claves; el resto de la configuración se conserva. */
require_once '/usr/local/emhttp/plugins/zipmount/include/comun.php';

function palabras_validas($w) {
	$w = trim(preg_replace('/\s+/', ' ', (string)$w));
	if (!preg_match('/^[\p{L}\p{N} ]*$/u', $w)) zm_json(false, zm('err_valor', $w));
	return $w;
}

$v = [];
switch ($_POST['seccion'] ?? '') {

case 'carpetas':   // carpetas vigiladas con sus opciones (vacío = valor global) y exclusiones
	$v = ['CARPETAS_SERIES' => [], 'CARPETA_PROF' => [], 'CARPETA_PALABRAS' => [], 'CARPETA_RENOMBRA' => [], 'EXCLUIR' => []];
	$prof = $_POST['prof'] ?? []; $pal = $_POST['palabras'] ?? []; $ren = $_POST['renombra'] ?? [];
	foreach ($_POST['carpeta'] ?? [] as $i => $c) {
		$c = rtrim(trim($c), '/');
		if ($c === '') continue;
		// ruta real bajo /mnt/X/… (nunca /mnt/user entero, /mnt/disks…), sin enlaces ni caracteres de control
		$r = zm_carpeta_mnt($c);
		if ($r === null) zm_json(false, zm('err_carpeta', $c));
		$c = $r;
		$p = trim($prof[$i] ?? '');
		if ($p !== '' && (!ctype_digit($p) || (int)$p > 5)) zm_json(false, zm('err_valor', $p));
		$r = trim($ren[$i] ?? '');
		if ($r !== '' && !preg_match('/^[\p{L}\p{N} ._-]*\{n\}[\p{L}\p{N} ._-]*$/u', $r)) zm_json(false, zm('err_renombra', $r));
		$v['CARPETAS_SERIES'][] = $c; $v['CARPETA_PROF'][] = $p;
		$v['CARPETA_PALABRAS'][] = palabras_validas($pal[$i] ?? ''); $v['CARPETA_RENOMBRA'][] = $r;
	}
	foreach (preg_split('/\R/', $_POST['EXCLUIR'] ?? '') as $x) if (($x = trim($x)) !== '') $v['EXCLUIR'][] = $x;
	break;

case 'contenedores':   // la pila, en orden: los que usan las carpetas y los añadidos a mano
	$todos = zm_todos_contenedores();
	$v['CONTENEDORES_ARRANCAR'] = [];
	foreach ($_POST['orden'] ?? [] as $nombre) {
		if (!in_array($nombre, $todos, true)) zm_json(false, zm('err_valor', $nombre));
		if (!in_array($nombre, $v['CONTENEDORES_ARRANCAR'], true)) $v['CONTENEDORES_ARRANCAR'][] = $nombre;
	}
	$x = $_POST['PAUSA_CONTENEDORES'] ?? '';
	if (!ctype_digit($x) || (int)$x > 3600) zm_json(false, zm('err_valor', "PAUSA_CONTENEDORES=$x"));
	$v['PAUSA_CONTENEDORES'] = (int)$x;
	break;

case 'globales':
	$v['PALABRAS_QUITAR'] = palabras_validas($_POST['PALABRAS_QUITAR'] ?? '');
	$sf = trim($_POST['SUFIJO_UNICO'] ?? '');
	if (!preg_match('/^[\p{L}\p{N}]+$/u', $sf)) zm_json(false, zm('err_valor', "SUFIJO_UNICO=$sf"));
	$v['SUFIJO_UNICO'] = $sf;
	foreach (['ESPERA_ESTABLE' => 86400, 'MAX_ESPERA_PLEX' => 86400, 'PROFUNDIDAD' => 5] as $k => $max) {
		$x = $_POST[$k] ?? '';
		if (!ctype_digit($x) || (int)$x > $max) zm_json(false, zm('err_valor', "$k=$x"));
		$v[$k] = (int)$x;
	}
	$v['VERIFICAR_CRC'] = (($_POST['VERIFICAR_CRC'] ?? 'no') === 'si') ? 'si' : 'no';
	break;

default:
	zm_json(false, 'seccion?');
}

zm_escribe_cfg($v);
zm_json(true, zm('guardado'));
