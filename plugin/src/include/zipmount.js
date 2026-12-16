/* zipmount.js — funciones comunes de las pestañas (jQuery y swal los pone la webGUI). */
var zm = {
  csrf: '',
  msg: function(sel, texto, ok) { $(sel).text(texto).css('color', ok === false ? '#c62828' : ''); },
  // POST a accion.php o guardar.php; recarga la página si va bien (tras «espera» ms)
  post: function(url, datos, boton, sel, espera) {
    if (boton) boton.disabled = true;
    zm.msg(sel, '…');
    if ($.isArray(datos)) datos.push({name: 'csrf_token', value: zm.csrf}); else datos.csrf_token = zm.csrf;
    $.post('/plugins/zipmount/include/' + url, $.isArray(datos) ? $.param(datos) : datos, function(r) {
      zm.msg(sel, r.msg, r.ok);
      if (r.ok) setTimeout(function(){ location.reload(); }, espera === undefined ? 1500 : espera);
      else if (boton) boton.disabled = false;
    }, 'json').fail(function(x) { zm.msg(sel, 'HTTP ' + x.status, false); if (boton) boton.disabled = false; });
    return false;
  },
  accion: function(datos, boton, espera) { return zm.post('accion.php', datos, boton, '#zm-msg', espera); },
  guarda: function(form, extra) {
    var datos = $(form).serializeArray().concat(extra || []);
    return zm.post('guardar.php', datos, null, '#zm-msg', 1500);
  },
  confirma: function(titulo, texto, datos, espera) {
    swal({title: titulo, text: texto, type: 'warning', showCancelButton: true},
         function() { zm.accion(datos, null, espera); });
  }
};
