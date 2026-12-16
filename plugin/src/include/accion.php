<?PHP
/* accion.php — acciones de la pestaña Estado y de la sección de contenedores (POST con csrf_token).
 * Responde JSON {ok, msg}. Todo lo que llega se valida antes de pasarlo a zipmount.sh. */
require_once '/usr/local/emhttp/plugins/zipmount/include/comun.php';

$cfg  = zm_cfg();
$cmd  = $_POST['cmd'] ?? '';
$ruta = $_POST['ruta'] ?? '';
$sh   = 'bash ' . zm_arg(ZM_SCRIPT);

function en_segundo_plano($sh) { exec("setsid $sh escanea >/dev/null 2>&1 < /dev/null &"); }

switch ($cmd) {
case 'escanea':
	en_segundo_plano($sh);
	zm_json(true, zm('en_marcha'));

case 'monta':
	if (!is_file($ruta) || !zm_dentro($ruta, $cfg)) zm_json(false, zm('err_ruta'));
	exec("$sh monta " . zm_arg($ruta) . ' 2>&1', $out, $rc);
	zm_json($rc === 0, $rc === 0 ? zm('hecho') : implode("\n", $out));

case 'desmonta':
	if (!is_dir($ruta) || !zm_dentro($ruta, $cfg)) zm_json(false, zm('err_ruta'));
	exec("$sh desmonta " . zm_arg($ruta) . ' 2>&1', $out, $rc);
	zm_json($rc === 0, $rc === 0 ? zm('hecho') : implode("\n", $out));

case 'excluye':
case 'incluye':
	if (!is_file($ruta) || !zm_dentro($ruta, $cfg)) zm_json(false, zm('err_ruta'));
	exec("$sh $cmd " . zm_arg($ruta) . ' 2>&1', $out, $rc);
	if ($rc !== 0) zm_json(false, implode("\n", $out));
	en_segundo_plano($sh);   // la pasada desmonta (si nadie lo usa) o monta
	zm_json(true, zm('en_marcha'));

case 'quita_auto':
	if (!array_key_exists($ruta, zm_contenedores())) zm_json(false, zm('err_valor', $ruta));
	exec("$sh quita-autoarranque " . zm_arg($ruta) . ' 2>&1', $out, $rc);
	zm_json($rc === 0, $rc === 0 ? zm('auto_quitado', $ruta) : implode("\n", $out));

case 'manual_anade':
	$f = trim($_POST['archivo'] ?? ''); $p = rtrim(trim($_POST['punto'] ?? ''), '/');
	if (strpos($f, '/mnt/') !== 0 || !is_file($f)) zm_json(false, zm('err_archivo', $f));
	if (strpos($p, '/mnt/') !== 0 || strpos($p, '|') !== false || strpos($f, '|') !== false
	    || (file_exists($p) && (!is_dir($p) || count(scandir($p)) > 2)))
		zm_json(false, zm('err_punto', $p));
	$m = $cfg['MONTAJES_MANUALES'];
	foreach ($m as $x) if (explode('|', $x, 2)[1] === $p) zm_json(false, zm('err_punto', $p));
	$m[] = "$f|$p";
	zm_escribe_cfg(['MONTAJES_MANUALES' => $m]);
	en_segundo_plano($sh);
	zm_json(true, zm('en_marcha'));

case 'manual_quita':
	$m = array_values(array_filter($cfg['MONTAJES_MANUALES'], fn($x) => explode('|', $x, 2)[1] !== $ruta));
	if (count($m) === count($cfg['MONTAJES_MANUALES'])) zm_json(false, zm('err_ruta'));
	zm_escribe_cfg(['MONTAJES_MANUALES' => $m]);
	en_segundo_plano($sh);
	zm_json(true, zm('en_marcha'));

case 'analiza':   // vista previa de una compresión
	$ruta = zm_carpeta_mnt($ruta);
	if ($ruta === null) zm_json(false, zm('err_carpeta', $_POST['ruta'] ?? ''));
	$f = ($_POST['formato'] ?? '') === 'completa' ? 'completa' : 'temporadas';
	[$rc, $out] = zm_comprime('--simula --json --formato ' . $f . ' -- ' . zm_arg($ruta), false);
	$plan = json_decode($out, true);
	if (!is_array($plan)) zm_json(false, $out !== '' ? $out : "comprime.py: rc $rc");
	// errores y avisos con código: en el idioma de la web
	if (!empty($plan['codigo'])) $plan['error'] = zm('co_e_' . $plan['codigo'], ...($plan['args'] ?? []));
	$plan['aviso_txt'] = !empty($plan['aviso']) ? zm('co_' . $plan['aviso']) : '';
	$plan['vigilada'] = zm_dentro($ruta, $cfg);   // fuera de las carpetas vigiladas no se puede «borrar originales»
	zm_json(true, '', ['plan' => $plan]);

case 'encola':
	$ruta = zm_carpeta_mnt($ruta);
	if ($ruta === null) zm_json(false, zm('err_carpeta', $_POST['ruta'] ?? ''));
	$f = ($_POST['formato'] ?? '') === 'completa' ? 'completa' : 'temporadas';
	$ver = ($_POST['verificar'] ?? 'si') === 'no' ? 'no' : 'si';
	$bor = ($_POST['borrar'] ?? 'no') === 'si' ? 'si' : 'no';
	if ($bor === 'si') $ver = 'si';
	if ($bor === 'si' && !zm_dentro($ruta, $cfg)) zm_json(false, zm('co_borrar_fuera'));
	foreach (zm_estado_cola()['pendientes'] as $t) if (($t['serie'] ?? '') === $ruta) zm_json(false, zm('cola_ya', $ruta));
	@mkdir(ZM_COLA, 0755, true);
	$id = date('Ymd-His') . '-' . sprintf('%04d', random_int(0, 9999));
	file_put_contents(ZM_COLA . "/$id.trabajo", "serie=$ruta\nformato=$f\nverificar=$ver\nborrar=$bor\n");
	exec('setsid bash ' . zm_arg(ZM_PLUG . '/scripts/cola.sh') . ' >/dev/null 2>&1 < /dev/null &');
	zm_json(true, zm('encolado'));

case 'estado_cola':
	zm_json(true, '', ['cola' => zm_estado_cola()]);

case 'cancela':
	$pid = (int)trim((string)@file_get_contents(ZM_RUN . '/trabajo.pid'));
	if ($pid <= 1 || !file_exists("/proc/$pid")) zm_json(false, zm('cola_nada'));
	exec("kill -TERM -- -$pid 2>/dev/null || kill -TERM $pid");
	zm_json(true, zm('cancelando'));

case 'quita_trabajo':
	$id = basename($ruta);
	if (!preg_match('/^[0-9-]+$/', $id) || !is_file(ZM_COLA . "/$id.trabajo")) zm_json(false, zm('err_valor', $id));
	if (trim((string)@file_get_contents(ZM_RUN . '/trabajo.actual')) === $id) zm_json(false, zm('cola_en_curso'));
	unlink(ZM_COLA . "/$id.trabajo");
	zm_json(true, zm('hecho'));

case 'comprueba_sust':   // antes de sustituir: monta, compara, desmonta; la web pregunta con el resultado
	if (!is_file($ruta) || !zm_dentro($ruta, $cfg)) zm_json(false, zm('err_ruta'));
	[$rc, $out] = zm_comprime('--solo-sustituir --comprueba -- ' . zm_arg($ruta), false);
	$r = json_decode($out, true);
	if (!is_array($r) || ($r['resultado'] ?? '') === 'error') zm_json(false, $r['msg'] ?? $out);
	$r['tamano_h'] = zm_tamano($r['tamano']);
	zm_json(true, '', ['comp' => $r]);

case 'sustituye':   // cambia la carpeta original por el zip que tiene al lado (estado «conflicto»)
	if (!is_file($ruta) || !zm_dentro($ruta, $cfg)) zm_json(false, zm('err_ruta'));
	$por_cap = ($_POST['modo'] ?? '') === 'capitulos' ? '--por-capitulos ' : '';
	[$rc, $out] = zm_comprime("--solo-sustituir $por_cap-- " . zm_arg($ruta));
	zm_json($rc === 0, $rc === 0 ? zm('sustituido') : $out);
}
zm_json(false, 'cmd?');
