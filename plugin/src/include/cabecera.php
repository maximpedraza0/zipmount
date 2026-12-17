<?PHP
/* cabecera.php — estilos y JavaScript comunes; lo incluye cada pestaña. Necesita $var (webGUI). */
require_once '/usr/local/emhttp/plugins/zipmount/include/comun.php';
?>
<style>
.zm-tabla td, .zm-tabla th { padding: 4px 8px; vertical-align: middle; }
/* listas (Status, Containers…): filas compactas; los botones de unRAID traen márgenes y relleno grandes */
.zm-tabla.tablesorter td { padding: 2px 8px; }
.zm-tabla.tablesorter td input[type=button] { margin: 1px 4px 1px 0; padding: 2px 10px; min-width: 0; font-size: 0.85em; line-height: 1.5; }
.zm-st { display:inline-block; padding:1px 8px; border-radius:10px; font-size:0.9em; white-space:nowrap; }
.zm-montado, .zm-ok { background:#2e7d32; color:#fff; }
.zm-pendiente { background:#f9a825; color:#000; }
.zm-parado, .zm-excluido, .zm-gris { background:#757575; color:#fff; }
.zm-conflicto, .zm-falta, .zm-mal { background:#c62828; color:#fff; }
.zm-man, .zm-ayuda { font-size:0.9em; opacity:0.75; }
.zm-tip { opacity:0.55; cursor:help; margin-left:3px; }
.zm-tip:hover { opacity:1; }
.zm-aviso { padding:8px 12px; margin:8px 0; border-left:4px solid #c62828; background:rgba(198,40,40,0.08); }
</style>
<script src="/plugins/zipmount/include/zipmount.js?v=<?=filemtime(ZM_PLUG . '/include/zipmount.js')?>"></script>
<script>zm.csrf = "<?=$GLOBALS['var']['csrf_token'] ?? ''?>";</script>
