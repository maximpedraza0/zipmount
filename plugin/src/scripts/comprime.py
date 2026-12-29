#!/usr/bin/env python3
"""comprime.py — comprime una serie en zips sin compresión (ZIP_STORED) que zipmount monta.

Usa solo la biblioteca estándar (Python ≥ 3.11). En unRAID se ejecuta con el Python que trae
ratarmount, que escribe los nombres en UTF-8 con la marca 0x800 aunque no haya locale.

Formatos (la carpeta de montaje resultante es la misma ruta que tenía el original):
  temporadas  Serie/T1/…  →  Serie/Serie T1.zip            (zipmount lo monta en Serie/T1)
              Sin temporadas: Serie/…  →  Serie.zip junto a la carpeta  (se monta en Serie/)
  completa    Serie/      →  «Serie COMPLETA.zip» junto a la carpeta, con un
                             «Serie T1.zip» por temporada dentro      (se monta en Serie/)
              Las temporadas que ya son zips montados se copian tal cual (sin recomprimir) y los
              ficheros sueltos (pósters, «Especiales»…) van a la raíz del COMPLETA.

Uso:
  comprime.py SERIE [--formato temporadas|completa] [--simula] [--sin-verificar]
              [--borrar-originales] [--progreso FICHERO.json] [--zipmount RUTA/zipmount.sh]
Salida: 0 bien · 1 error · 2 uso · 3 sin espacio · 130 cancelado
"""

import argparse
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time
import zipfile

TROZO = 8 * 1024 * 1024
RE_TEMPORADA = re.compile(r'^(?:t|temporada|season|s|series)[ ._-]*0*(\d+)$', re.IGNORECASE)
BASURA = {'thumbs.db', 'desktop.ini', '.ds_store', '__macosx', '@eadir'}
SUFIJO_UNICO = 'COMPLETE'        # sufijo del zip único; se lee de la configuración de zipmount (SUFIJO_UNICO)
MARGEN = 2 * 1024 ** 3          # espacio libre que se deja de sobra en el disco de destino


class Cancelado(Exception):
    pass


SALIDA_LOG = sys.stdout          # con --json va a stderr: stdout queda solo para el JSON


def _carga_mensajes():
    """Mensajes en el idioma de la webGUI de unRAID (mismo fichero que zipmount.sh y cola.sh)."""
    idioma = os.environ.get('ZIPMOUNT_IDIOMA')
    if not idioma:
        try:
            idioma = 'es' if re.search(r'^locale="es', open('/boot/config/plugins/dynamix/dynamix.cfg').read(), re.M) else 'en'
        except OSError:
            idioma = 'en'
    ruta = os.environ.get('ZIPMOUNT_MENSAJES') or os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'include', 'mensajes.tsv')
    res = {}
    try:
        for l in open(ruta, encoding='utf-8'):
            c = l.rstrip('\n').split('\t')
            if len(c) >= 2 and c[0] and not c[0].startswith('#'):
                res[c[0]] = c[2] if idioma == 'es' and len(c) > 2 and c[2] else c[1]
    except OSError:
        pass
    return res


MENSAJES = _carga_mensajes()


def m(clave, *args):
    """Texto traducido de mensajes.tsv, con los %s rellenados."""
    texto = MENSAJES.get(clave, clave)
    return texto % args if args else texto


def log(msg):
    print(time.strftime('%H:%M:%S'), msg, flush=True, file=SALIDA_LOG)


class Fallo(Exception):
    """Error explicable al usuario: código (para que la web lo traduzca) + argumentos + texto."""
    def __init__(self, codigo, texto, *args):
        super().__init__(texto)
        self.codigo, self.args_ = codigo, list(args)


def humano(n):
    for u in ('B', 'KB', 'MB', 'GB', 'TB'):
        if n < 1024 or u == 'TB':
            return f'{n:.1f} {u}' if u != 'B' else f'{n} B'
        n /= 1024


# ---------------------------------------------------------------- inventario

def es_basura(nombre):
    return nombre.startswith('.') or nombre.lower() in BASURA


def otro_montaje(ruta, dev):
    """¿RUTA está en otro sistema de ficheros que DEV (el de la raíz)? No vale os.path.ismount: con la
    raíz tapada (/proc/PID/fd/N) el «..» de una subcarpeta sube al montaje de encima y todo parece montaje."""
    try:
        return os.stat(ruta).st_dev != dev
    except OSError:
        return True


def lista_ficheros(raiz):
    """[(ruta_relativa, ruta_absoluta, tamaño)] ordenada; sin ocultos ni basura; no entra en montajes."""
    res = []
    dev = os.stat(raiz).st_dev
    for d, subdirs, ficheros in os.walk(raiz):
        subdirs[:] = sorted(s for s in subdirs
                            if not es_basura(s) and not otro_montaje(os.path.join(d, s), dev))
        for f in sorted(ficheros):
            if es_basura(f):
                continue
            ab = os.path.join(d, f)
            if os.path.islink(ab) or not os.path.isfile(ab):
                continue
            res.append((os.path.relpath(ab, raiz).replace(os.sep, '/'), ab, os.path.getsize(ab)))
    return res


RE_ESTADO_ZM = re.compile(r'^\..+\.(?:estado|estado\.tmp|nomontar|indice|zip\.parcial)$')


def no_comparado(raiz, en_zip, sin_videos=False):
    """Lo que hay bajo RAIZ (incluidos ocultos y enlaces) que no está en el zip con la misma ruta:
    se borraría sin haberlo comparado. Fuera quedan los ficheros de estado del propio zipmount y la
    basura del sistema. sin_videos: no cuenta los vídeos (en modo «capítulos» ya los ha comparado
    compara_capitulos). No entra en otros montajes ni sigue enlaces."""
    res = []
    dev = os.stat(raiz).st_dev
    for d, subdirs, ficheros in os.walk(raiz):
        sigue = []
        for s_ in sorted(subdirs):
            ab = os.path.join(d, s_)
            rel = os.path.relpath(ab, raiz).replace(os.sep, '/')
            if os.path.islink(ab):
                res.append(rel + ' →')            # enlace a carpeta: no se entra, pero se borraría
            elif s_.lower() not in BASURA and not otro_montaje(ab, dev):
                sigue.append(s_)
        subdirs[:] = sigue
        for f in sorted(ficheros):
            if f.lower() in BASURA or RE_ESTADO_ZM.match(f):
                continue
            ab = os.path.join(d, f)
            rel = os.path.relpath(ab, raiz).replace(os.sep, '/')
            if rel in en_zip:
                continue
            if sin_videos and not os.path.islink(ab) and f.rsplit('.', 1)[-1].lower() in VIDEO:
                continue
            res.append(rel + (' →' if os.path.islink(ab) else ''))
    return res


# ---------------------------------------------------------------- capítulos (para «Sustituir» con otra versión)

VIDEO = {'mkv', 'avi', 'mp4', 'm4v', 'mov', 'wmv', 'mpg', 'mpeg', 'ts', 'm2ts', 'webm', 'flv', 'ogm', 'divx', 'vob'}
RE_ESPECIALES = re.compile(r'^(?:specials?|especial(?:es)?|extras?)$', re.IGNORECASE)
RE_SXE = re.compile(r'(?<![a-z0-9])s(\d{1,2})[ ._-]*e(\d{1,3})((?:[ ._-]*-?[ ._-]*e\d{1,3})*)(?!\d)', re.IGNORECASE)
RE_NXN = re.compile(r'(?<![a-z0-9])(\d{1,2})x(\d{2,3})((?:-(?:\d{1,2}x)?\d{2,3})*)(?!\d)', re.IGNORECASE)
RE_INICIO = re.compile(r'^(?:e|ep|episodio|episode|cap[ií]tulo|chapter)?[ ._-]*(\d{1,3})((?:-e?\d{1,3})*)(?![\dx])', re.IGNORECASE)


def _resto(t):
    """Números extra de un capítulo doble («E02E03», «-02», «-1x03»): devuelve los episodios."""
    return [int(x) for x in re.findall(r'(\d+)(?=\D*$|[^\dx]|$)', re.sub(r'\d{1,2}x(?=\d)', '', t, flags=re.I))] if t else []


def _crecientes(eps):
    """Un capítulo doble solo cuenta si los números siguen subiendo («05-06»); si no, solo el primero."""
    res = eps[:1]
    for n in eps[1:]:
        if n <= res[-1]:
            break
        res.append(n)
    return res


def capitulos(rel):
    """Capítulos de un vídeo por su ruta relativa: [(temporada, episodio)], o None si no se sabe.
    T1/01, 1x01, S01E01, s1e1, Season 1/1 y Temporada 1/E01 dan lo mismo; los ceros no cuentan.
    Con temporada en la carpeta, el nombre solo vale si dice la misma (evita «x264», «1920x1080»)."""
    partes = rel.split('/')
    nombre = partes[-1]
    if nombre.rsplit('.', 1)[-1].lower() not in VIDEO:
        return None
    temp = None
    for c in partes[:-1]:
        x = RE_TEMPORADA.match(c)
        if x:
            temp = int(x.group(1))
        elif RE_ESPECIALES.match(c):
            temp = 0
    base = nombre.rsplit('.', 1)[0]
    for rx in (RE_SXE, RE_NXN):
        for x in rx.finditer(base):
            t, e = int(x.group(1)), int(x.group(2))
            if temp is not None and t != temp:
                continue
            eps = [e] + _resto(x.group(3))
            if len(eps) == 2 and eps[1] > eps[0] + 1 and '-' in x.group(3):   # rango 01-03
                eps = list(range(eps[0], eps[1] + 1))
            return [(t, n) for n in _crecientes(eps)]
    if temp is not None:
        x = RE_INICIO.match(base)
        if x:
            eps = [int(x.group(1))] + _resto(x.group(2))
            if len(eps) == 2 and eps[1] > eps[0] + 1:   # rango 01-03
                eps = list(range(eps[0], eps[1] + 1))
            return [(temp, n) for n in _crecientes(eps)]
    return None


def lista_videos(raiz):
    """[ruta_relativa] de los vídeos bajo RAIZ, entrando también en los montajes (temporadas en zip)."""
    res = []
    for d, subdirs, ficheros in os.walk(raiz):
        subdirs[:] = sorted(s for s in subdirs if not es_basura(s))
        for f in sorted(ficheros):
            if not es_basura(f) and f.rsplit('.', 1)[-1].lower() in VIDEO:
                res.append(os.path.relpath(os.path.join(d, f), raiz).replace(os.sep, '/'))
    return res


def compara_capitulos(original, montaje):
    """Compara por capítulos: dict con faltan (en el zip), sobran (solo en el zip), sin_numero
    (vídeos del original sin temporada/episodio), n_orig, n_zip. Cada lista: [(«1x01», ruta)]."""
    def mapa(raiz):
        caps, sin = {}, []
        for rel in lista_videos(raiz):
            c = capitulos(rel)
            if not c:
                sin.append(rel)
            for k in c or []:
                caps.setdefault(k, rel)
        return caps, sin
    co, so = mapa(original)
    cz, _ = mapa(montaje)
    et = lambda k: f'{k[0]}x{k[1]:02d}'
    return {'faltan': [(et(k), co[k]) for k in sorted(set(co) - set(cz))],
            'sobran': [(et(k), cz[k]) for k in sorted(set(cz) - set(co))],
            'sin_numero': so, 'n_orig': len(co), 'n_zip': len(cz)}


def tamano_arbol(raiz):
    """(ficheros, bytes) de todo lo que hay bajo RAIZ sin entrar en montajes: lo que se borraría."""
    n = t = 0
    dev = os.stat(raiz).st_dev
    for d, subdirs, ficheros in os.walk(raiz):
        subdirs[:] = [s for s in subdirs if not otro_montaje(os.path.join(d, s), dev)]
        for f in ficheros:
            p = os.path.join(d, f)
            if os.path.isfile(p) and not os.path.islink(p):
                n, t = n + 1, t + os.path.getsize(p)
    return n, t


LOG_ZM = '/var/log/zipmount.log'     # el de la pestaña Log (zipmount.sh cfg → LOG)


def log_zm(msg):
    """Al log de zipmount (pestaña Log), además del propio."""
    log(msg)
    try:
        with open(LOG_ZM, 'a', encoding='utf-8') as f:
            for l in msg.split('\n'):
                f.write(time.strftime('%Y-%m-%d %H:%M:%S ') + l + '\n')
    except OSError:
        pass


def zip_de_montaje(serie, carpeta):
    """Si SERIE/CARPETA es el montaje de un zip de zipmount, la ruta de ese zip (por su .estado)."""
    est = os.path.join(serie, f'.{carpeta}.estado')
    try:
        with open(est) as f:
            for l in f:
                if l.startswith('archivo='):
                    z = os.path.join(serie, l.strip().split('=', 1)[1])
                    return z if os.path.isfile(z) else None
    except OSError:
        pass
    return None


def analiza(serie):
    """Inventario de la serie: dict con
       temporadas  [{'nombre','num','ficheros'| 'zip','entradas','tamano'}] ordenadas por número
                   (carpetas normales, o zips de zipmount ya montados en su carpeta)
       sueltos     nombres de lo demás de la raíz (sin los zips de temporada)"""
    temporadas, sueltos, zips = [], [], set()
    for e in sorted(os.listdir(serie)):
        if es_basura(e):
            continue
        ab = os.path.join(serie, e)
        m = RE_TEMPORADA.match(e)
        if os.path.isdir(ab) and m:
            if os.path.ismount(ab):
                z = zip_de_montaje(serie, e)
                if not z:
                    log(m('p_montada_sin_zip', e))
                    continue
                with zipfile.ZipFile(z) as zf:
                    entradas = [(i.filename, None, i.file_size) for i in zf.infolist() if not i.is_dir()]
                temporadas.append({'nombre': e, 'num': int(m.group(1)), 'zip': z, 'entradas': entradas,
                                   'tamano': os.path.getsize(z)})
                zips.add(os.path.basename(z))
            else:
                fich = lista_ficheros(ab)
                temporadas.append({'nombre': e, 'num': int(m.group(1)), 'ficheros': fich,
                                   'tamano': sum(t for _, _, t in fich)})
        else:
            sueltos.append(e)
    temporadas.sort(key=lambda t: t['num'])
    return {'temporadas': temporadas, 'sueltos': [x for x in sueltos if x not in zips]}


def ficheros_sueltos(serie, sueltos):
    """Los sueltos de la raíz, como ficheros [(rel, abs, tamaño)] (las carpetas, enteras)."""
    res = []
    for e in sueltos:
        ab = os.path.join(serie, e)
        if os.path.isfile(ab) and not os.path.islink(ab):
            res.append((e, ab, os.path.getsize(ab)))
        elif os.path.isdir(ab) and not os.path.ismount(ab):
            res += [(f'{e}/{r}', a, t) for r, a, t in lista_ficheros(ab)]
    return res


# ---------------------------------------------------------------- espacio

def libre_destino(directorio):
    """Mayor hueco de un solo disco donde puede caer el fichero. En unRAID, /mnt/user es la suma de
    discos pero un fichero no se reparte: cuenta el disco más libre."""
    if os.environ.get('COMPRIME_LIBRE_PRUEBA'):          # solo para pruebas
        return int(os.environ['COMPRIME_LIBRE_PRUEBA'])
    if directorio.startswith('/mnt/user/'):
        discos = [os.path.join('/mnt', d) for d in os.listdir('/mnt')
                  if re.match(r'^(disk\d+|cache.*)$', d) and os.path.ismount(os.path.join('/mnt', d))]
        if discos:
            return max(shutil.disk_usage(d).free for d in discos)
    return shutil.disk_usage(directorio).free


# ---------------------------------------------------------------- progreso

class Progreso:
    def __init__(self, ruta, serie, total, datos=None):
        # total: bytes de trabajo (escritura + verificación); datos: tamaño de la serie
        self.ruta, self.serie, self.total, self.datos = ruta, serie, total, datos or total
        self.hecho, self.inicio, self.fase, self.ultimo = 0, time.time(), '', 0.0

    def escribe(self, estado='trabajando', forzar=False):
        ahora = time.time()
        if not self.ruta or (not forzar and ahora - self.ultimo < 1):
            return
        self.ultimo = ahora
        dur = max(ahora - self.inicio, 0.001)
        vel = self.hecho / dur
        datos = {'estado': estado, 'serie': self.serie, 'fase': self.fase, 'hecho': self.hecho,
                 'total': self.total, 'datos': self.datos, 'velocidad': int(vel),
                 'eta': int((self.total - self.hecho) / vel) if vel > 0 else None,
                 'inicio': int(self.inicio), 'pid': os.getpid()}
        tmp = self.ruta + '.tmp'
        with open(tmp, 'w') as f:
            json.dump(datos, f)
        os.replace(tmp, self.ruta)

    def suma(self, n):
        self.hecho += n
        self.escribe()


# ---------------------------------------------------------------- escritura

def zinfo_de(ab, rel):
    zi = zipfile.ZipInfo.from_file(ab, rel, strict_timestamps=False)
    zi.compress_type = zipfile.ZIP_STORED
    return zi


def escribe_ficheros(zf, ficheros, prog):
    for rel, ab, tam in ficheros:
        with open(ab, 'rb') as src, zf.open(zinfo_de(ab, rel), 'w', force_zip64=True) as dst:
            while True:
                b = src.read(TROZO)
                if not b:
                    break
                dst.write(b)
                prog.suma(len(b))


def crea_nuevo(ruta):
    """Abre RUTA recién creada: nunca a través de un enlace que alguien haya dejado con ese nombre."""
    try:
        os.unlink(ruta)
    except FileNotFoundError:
        pass
    return os.fdopen(os.open(ruta, os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o666), 'w+b')


def escribe_zip(destino, ficheros, prog):
    with crea_nuevo(destino) as sal, zipfile.ZipFile(sal, 'w', zipfile.ZIP_STORED, allowZip64=True) as zf:
        escribe_ficheros(zf, ficheros, prog)


def copia_flujo(src, dst, prog):
    with open(src, 'rb') as f:
        while True:
            b = f.read(TROZO)
            if not b:
                break
            dst.write(b)
            prog.suma(len(b))


def escribe_completa(destino, serie_nombre, temporadas, sueltos_f, prog):
    """Zip exterior con un zip por temporada dentro, escrito en un solo paso (sin ficheros
    intermedios): el zip interior se escribe en flujo dentro de la entrada del exterior, o se copia
    tal cual si la temporada ya era un zip. Los sueltos van a la raíz del exterior."""
    with crea_nuevo(destino) as sal, zipfile.ZipFile(sal, 'w', zipfile.ZIP_STORED, allowZip64=True) as ext:
        for t in temporadas:
            prog.fase = t['nombre']
            zi = zipfile.ZipInfo(f'{serie_nombre} {t["nombre"]}.zip', time.localtime()[:6])
            zi.compress_type = zipfile.ZIP_STORED
            zi.external_attr = (0o100000 | 0o644) << 16   # fichero normal, rw-r--r--
            with ext.open(zi, 'w', force_zip64=True) as flujo:
                if 'zip' in t:
                    copia_flujo(t['zip'], flujo, prog)
                else:
                    with zipfile.ZipFile(flujo, 'w', zipfile.ZIP_STORED, allowZip64=True) as inte:
                        escribe_ficheros(inte, t['ficheros'], prog)
        if sueltos_f:
            prog.fase = 'extras'
            escribe_ficheros(ext, sueltos_f, prog)


# ---------------------------------------------------------------- verificación

def compara(zf, ficheros, prog, quien, solo=None):
    """Nombres y tamaños iguales a los originales, y CRC correcto releyendo todo desde disco.
    solo: si se da, compara únicamente esas entradas del zip (las demás las comprueba otro)."""
    esperado = {rel: tam for rel, _, tam in ficheros}
    infos = [i for i in zf.infolist() if not i.is_dir() and (solo is None or i.filename in solo)]
    hay = {i.filename: i.file_size for i in infos}
    if esperado != hay:
        faltan = sorted(set(esperado) - set(hay))[:5]
        sobran = sorted(set(hay) - set(esperado))[:5]
        distintos = sorted(k for k in set(esperado) & set(hay) if esperado[k] != hay[k])[:5]
        raise RuntimeError(m('r_contenido', quien, faltan, sobran, distintos))
    for i in infos:
        if i.flag_bits & 0x800 == 0 and not i.filename.isascii():
            raise RuntimeError(m('r_utf8', quien, i.filename))
        with zf.open(i) as f:          # zipfile comprueba el CRC al llegar al final
            while True:
                b = f.read(TROZO)
                if not b:
                    break
                prog.suma(len(b))


def verifica_zip(ruta, ficheros, prog):
    with zipfile.ZipFile(ruta) as zf:
        compara(zf, ficheros, prog, os.path.basename(ruta))


def verifica_completa(ruta, serie_nombre, temporadas, sueltos_f, prog):
    with zipfile.ZipFile(ruta) as ext:
        interiores = {f'{serie_nombre} {t["nombre"]}.zip': t for t in temporadas}
        esperados = sorted(list(interiores) + [r for r, _, _ in sueltos_f])
        if sorted(i.filename for i in ext.infolist() if not i.is_dir()) != esperados:
            raise RuntimeError(m('r_entradas', os.path.basename(ruta)))
        for nombre, t in interiores.items():
            prog.fase = f'verificando {t["nombre"]}'
            if 'zip' in t and ext.getinfo(nombre).file_size != t['tamano']:
                raise RuntimeError(m('r_tam_zip', nombre))
            with ext.open(nombre) as flujo, zipfile.ZipFile(flujo) as inte:
                compara(inte, t['entradas'] if 'zip' in t else t['ficheros'], prog, nombre)
        if sueltos_f:
            prog.fase = 'verificando extras'
            compara(ext, sueltos_f, prog, os.path.basename(ruta), solo={r for r, _, _ in sueltos_f})


# ---------------------------------------------------------------- cambio carpeta → zip montado

def ficheros_iguales(a, b, ignora=()):
    """ignora: nombres que solo están en el montaje (los zips interiores, que ratarmount enseña
    también como fichero junto a su carpeta)."""
    la = [(r, t) for r, _, t in lista_ficheros(a)]
    lb = [(r, t) for r, _, t in lista_ficheros(b) if r not in ignora]
    return la == lb


def norma_temporadas(lista, carpetas_extra):
    """Para comparar un COMPLETA montado: la carpeta de cada temporada se reduce a su número, porque
    zipmount puede llamarla «T1» o «Season 1» (renombrado por carpeta vigilada)."""
    res = []
    for rel, tam in lista:
        top, _, resto = rel.partition('/')
        if resto and top not in carpetas_extra:
            n = re.findall(r'\d+', top)
            if n:
                top = f'#{int(n[-1])}'
        res.append((f'{top}/{resto}' if resto else top, tam))
    return sorted(res)


def ocupado(punto):
    return subprocess.run(['fuser', '-sm', punto], capture_output=True).returncode == 0


def retira_tapado(ruta, punto):
    """Desmonta un montaje que ha quedado TAPADO por otro (alcanzable solo por /proc/PID/fd/N/…):
    umount2 directo, porque la orden umount canonicaliza la ruta y acabaría en el montaje de encima.
    Después termina su ratarmount (el que tiene PUNTO como último argumento)."""
    import ctypes
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.umount2(ruta.encode(), 2) != 0:      # MNT_DETACH
        raise RuntimeError(m('r_tapado', punto, os.strerror(ctypes.get_errno())))
    for pid in filter(str.isdigit, os.listdir('/proc')):
        try:
            args = open(f'/proc/{pid}/cmdline', 'rb').read().split(b'\0')
        except OSError:
            continue
        args = [x.decode(errors='replace') for x in args if x]
        if args and args[-1] == punto and any('ratarmount' in x for x in args):
            try:
                os.kill(int(pid), signal.SIGTERM)
            except OSError:
                pass


def sustituye(carpeta, zip_ruta, zipmount, ignora=(), esperado=None, previos=(), extras=frozenset(),
               modo='identico', solo_comprobar=False, automatico=False):
    """Cambia la carpeta original por el zip montado en la misma ruta, SIN HUECO para Plex:
      1. abre un descriptor de la carpeta original (por él se seguirá viendo lo de debajo);
      2. monta el zip ENCIMA de la carpeta, que sigue llena: quien mire pasa de ver los originales a ver
         el zip, con las mismas rutas, sin que la carpeta llegue a estar vacía ni se renombre;
      3. compara el montaje con los originales (por el descriptor) o con «esperado»;
      4. solo entonces retira los montajes de temporada que quedaron tapados (previos) y borra los
         originales por debajo. Si algo falla antes del paso 4, se desmonta y todo queda como estaba.
    esperado: [(rel, tamaño)] que debe verse en el montaje (si no, lo que había en la carpeta);
    previos: [(punto, zip)] montajes de temporada dentro de la carpeta (COMPLETA hecho a partir de zips);
    extras: nombres de la raíz que no son temporadas (ficheros y carpetas sueltos).
    modo: «identico» (mismos ficheros) o «capitulos» (el zip tiene todos los capítulos del original,
    aunque sean otros ficheros: otra versión). solo_comprobar: monta, compara, desmonta y devuelve
    {resultado: identico|capitulos|distinto, ficheros, tamano, + lo de compara_capitulos, solo_carpeta}.
    automatico: compresión con «borrar originales» (nadie ha visto la lista de lo que se borra): si hay
    algo que no va en el zip (ocultos, enlaces…), no se borra nada."""
    for punto, _ in previos:
        if ocupado(punto):
            raise Fallo('ocupado', m('f_ocupado', punto), punto)
    if os.path.ismount(carpeta):
        raise RuntimeError(m('r_ya_montaje', carpeta))
    fd = os.open(carpeta, os.O_RDONLY | os.O_DIRECTORY)
    debajo = f'/proc/{os.getpid()}/fd/{fd}'
    try:
        try:
            r = subprocess.run(['bash', zipmount, 'monta', zip_ruta, carpeta, '--encima'], capture_output=True, text=True)
            if r.returncode != 0 or not os.path.ismount(carpeta):
                raise RuntimeError(m('r_no_monta', zip_ruta, f'{r.stdout.strip()} {r.stderr.strip()}'.strip()))
            en_montaje = lista_ficheros(carpeta)
            en_zip = {r_ for r_, _, _ in en_montaje}        # todo lo que enseña el montaje (zips interiores incluidos)
            visto = [(r_, t) for r_, _, t in en_montaje if r_ not in ignora]
            if esperado is None:
                iguales = [(r_, t) for r_, _, t in lista_ficheros(debajo)] == visto
            else:
                iguales = norma_temporadas(visto, extras) == norma_temporadas(esperado, extras)
            cmp = None
            if not iguales:
                cmp = compara_capitulos(debajo, carpeta)
            if solo_comprobar:
                n, t = tamano_arbol(debajo)
                res = {'ficheros': n, 'tamano': t, 'faltan': [], 'sobran': [], 'sin_numero': []}
                if iguales:
                    res['resultado'] = 'identico'
                else:
                    res.update(cmp)
                    res['resultado'] = 'capitulos' if cmp['n_orig'] and not cmp['faltan'] and not cmp['sin_numero'] else 'distinto'
                # todo lo que se borraría sin estar en el zip (subtítulos, nfo, ocultos, enlaces…): la web lo nombra
                res['solo_carpeta'] = no_comparado(debajo, en_zip, sin_videos=not iguales)
                return res
            if not iguales and not (modo == 'capitulos' and cmp['n_orig'] and not cmp['faltan'] and not cmp['sin_numero']):
                raise RuntimeError(m('r_no_coincide', zip_ruta))
            if automatico:
                # compresión automática (nadie ha visto la lista): si hay algo que no va en el zip, no se borra nada
                resto = no_comparado(debajo, en_zip)
                if resto:
                    raise RuntimeError(m('r_no_comparado', carpeta, len(resto), ', '.join(resto[:20]) + (', …' if len(resto) > 20 else '')))
            borrado = tamano_arbol(debajo)
        except BaseException:
            if os.path.ismount(carpeta):
                subprocess.run(['bash', zipmount, 'desmonta', carpeta], capture_output=True)
            if not solo_comprobar:
                log(m('p_vuelta_atras', carpeta, zip_ruta))
            raise
        finally:
            if solo_comprobar and os.path.ismount(carpeta):
                subprocess.run(['bash', zipmount, 'desmonta', carpeta], capture_output=True)
        # A partir de aquí todo el mundo ve ya el zip: se limpia lo de debajo.
        for punto, _ in previos:
            retira_tapado(f'{debajo}/{os.path.basename(punto)}', punto)
        for e in os.listdir(debajo):
            p = f'{debajo}/{e}'
            if os.path.isdir(p) and not os.path.islink(p):
                shutil.rmtree(p)
            else:
                os.remove(p)
    finally:
        os.close(fd)
    log(m('p_sustituido', carpeta))
    log_zm(m('z_sust_borrado', carpeta, os.path.basename(zip_ruta), borrado[0], humano(borrado[1])))
    if cmp and cmp['sobran']:
        log_zm(m('z_sust_nuevos', len(cmp['sobran']), ', '.join(k for k, _ in cmp['sobran'])))
    return None


# ---------------------------------------------------------------- principal

def solo_sustituir(zip_ruta, zipmount, modo='identico', comprobar=False):
    """Cambia la carpeta original por un zip que ya existe a su lado (botón «Replace folder» de la web).
    comprobar: no cambia nada; escribe en stdout el JSON de la comparación (para el aviso de la web)
    y, si no coincide, el detalle en el log de zipmount."""
    zip_ruta = os.path.abspath(zip_ruta)
    r = subprocess.run(['bash', zipmount, 'nombre', zip_ruta], capture_output=True, text=True)
    carpeta = r.stdout.strip()
    if not carpeta or not os.path.isdir(carpeta) or os.path.ismount(carpeta):
        log(m('p_sin_original', zip_ruta, carpeta or '?'))
        if comprobar:
            print(json.dumps({'resultado': 'error', 'msg': m('p_sin_original', zip_ruta, carpeta or '?')}, ensure_ascii=False))
        return 1
    with zipfile.ZipFile(zip_ruta) as z:   # zips interiores del formato «completa»: el montaje los enseña además
        ignora = {n for n in z.namelist() if '/' not in n and n.lower().endswith('.zip')}
    try:
        kw = {'modo': modo, 'solo_comprobar': comprobar}
        inv = analiza(carpeta)
        if ignora and inv['temporadas']:   # un COMPLETA: puede que sus temporadas estén montadas como zips sueltos
            t = trabajos(carpeta, 'completa', inv)[0]
            res = sustituye(carpeta, zip_ruta, zipmount, ignora | t['ignora'], t['esperado'], t['previos'], t['extras'], **kw)
        else:
            res = sustituye(carpeta, zip_ruta, zipmount, ignora, **kw)
    except Exception as e:
        log(m('p_error', e))
        if comprobar:
            print(json.dumps({'resultado': 'error', 'msg': str(e)}, ensure_ascii=False))
        return 1
    if comprobar:
        if res['resultado'] == 'distinto':
            log_zm(m('z_sust_distinto', os.path.basename(zip_ruta), carpeta))
            for clave, lista in (('z_faltan', res['faltan']), ('z_sobran', res['sobran'])):
                if lista:
                    log_zm(m(clave, len(lista), '; '.join(f'{k} «{os.path.basename(r)}»' for k, r in lista)))
            if res['sin_numero']:
                log_zm(m('z_sin_numero', len(res['sin_numero']), '; '.join(f'«{r}»' for r in res['sin_numero'])))
            if not res['n_orig'] and not res['sin_numero']:
                log_zm(m('z_sin_videos'))
        print(json.dumps(res, ensure_ascii=False))
        return 0
    log(m('p_hecho'))
    return 0


def trabajos(serie, formato, inv):
    """Lista de trabajos (dicts): tipo, destino, carpeta, tamano, n, y según el tipo
       zip:      ficheros
       completa: temporadas, sueltos_f, ignora, esperado, previos"""
    padre, nombre = os.path.split(serie)
    temps = inv['temporadas']
    if formato == 'completa':
        if not temps:   # sin carpetas de temporada (miniserie con los capítulos sueltos): un zip de la carpeta
            fich = lista_ficheros(serie)
            return [{'tipo': 'zip', 'destino': os.path.join(padre, f'{nombre} {SUFIJO_UNICO}.zip'), 'carpeta': serie,
                     'ficheros': fich, 'tamano': sum(x[2] for x in fich), 'n': len(fich)}]
        sueltos_f = ficheros_sueltos(serie, inv['sueltos'])
        esperado = [(f'{t["nombre"]}/{r}', tam) for t in temps
                    for r, _, tam in (t['entradas'] if 'zip' in t else t['ficheros'])] + \
                   [(r, tam) for r, _, tam in sueltos_f]
        n = sum(len(t['entradas'] if 'zip' in t else t['ficheros']) for t in temps) + len(sueltos_f)
        return [{'tipo': 'completa', 'destino': os.path.join(padre, f'{nombre} {SUFIJO_UNICO}.zip'),
                 'carpeta': serie, 'temporadas': temps, 'sueltos_f': sueltos_f,
                 'tamano': sum(t['tamano'] for t in temps) + sum(x[2] for x in sueltos_f), 'n': n,
                 'ignora': {f'{nombre} {t["nombre"]}.zip' for t in temps},
                 'esperado': esperado,
                 'previos': [(os.path.join(serie, t['nombre']), t['zip']) for t in temps if 'zip' in t],
                 'extras': frozenset(inv['sueltos'])}]
    carpetas = [t for t in temps if 'zip' not in t]
    if not carpetas:
        if temps:      # todas las temporadas ya son zips: nunca hacer un zip de zips
            return []
        fich = lista_ficheros(serie)
        return [{'tipo': 'zip', 'destino': os.path.join(padre, f'{nombre}.zip'), 'carpeta': serie,
                 'ficheros': fich, 'tamano': sum(x[2] for x in fich), 'n': len(fich)}]
    return [{'tipo': 'zip', 'destino': os.path.join(serie, f'{nombre} {t["nombre"]}.zip'),
             'carpeta': os.path.join(serie, t['nombre']), 'ficheros': t['ficheros'],
             'tamano': t['tamano'], 'n': len(t['ficheros'])} for t in carpetas]


def plan(serie, formato, zipmount):
    """Qué haría. Devuelve (res, pendientes): res es un dict para la web (JSON), con «error» y
    «codigo» (para traducir: completa_sin_temporadas, nombre_distinto, sin_espacio) y «aviso»."""
    res = {'serie': serie, 'formato': formato, 'temporadas': [], 'sueltos': [], 'zips': [], 'saltados': [],
           'total': 0, 'mayor': 0, 'libre': 0, 'error': None, 'codigo': None, 'args': [], 'aviso': None, 'salida': 0}
    inv = analiza(serie)
    res['temporadas'] = [{'nombre': t['nombre'], 'zip': t.get('zip'), 'tamano': t['tamano'],
                          'ficheros': len(t['entradas'] if 'zip' in t else t['ficheros'])} for t in inv['temporadas']]
    res['sueltos'] = inv['sueltos'] if inv['temporadas'] else []
    try:
        lista = trabajos(serie, formato, inv)
        if formato == 'temporadas' and not lista and inv['temporadas']:
            res['aviso'] = 'ya_por_temporadas'
        if formato == 'completa' and not inv['temporadas']:
            res['aviso'] = 'completa_plana'
        pendientes = []
        for t in lista:
            if os.path.exists(t['destino']):
                res['saltados'].append({'zip': t['destino'], 'motivo': 'existe'})
            elif not t['n']:
                res['saltados'].append({'zip': t['destino'], 'motivo': 'vacia'})
            else:
                pendientes.append(t)
                res['zips'].append({'zip': t['destino'], 'carpeta': t['carpeta'], 'ficheros': t['n'],
                                    'tamano': t['tamano'],
                                    'reusa': [os.path.basename(z) for _, z in t.get('previos', [])]})
        if not pendientes:
            return res, []
        if os.path.isfile(zipmount):        # zipmount debe montar cada zip justo en su carpeta original
            for t in pendientes:
                r = subprocess.run(['bash', zipmount, 'nombre', t['destino']], capture_output=True, text=True)
                if r.stdout.strip() != t['carpeta']:
                    args = (os.path.basename(t['destino']), r.stdout.strip(), t['carpeta'])
                    raise Fallo('nombre_distinto', m('f_nombre_distinto', *args), *args)
        res['total'] = sum(t['tamano'] for t in pendientes)
        res['mayor'] = max(t['tamano'] for t in pendientes)
        res['libre'] = libre_destino(os.path.dirname(pendientes[0]['destino']))
        if res['libre'] < res['mayor'] + MARGEN:
            raise Fallo('sin_espacio', m('f_sin_espacio'))
        return res, pendientes
    except Fallo as f:
        res.update(error=str(f), codigo=f.codigo, args=f.args_, salida=3 if f.codigo == 'sin_espacio' else 1)
        return res, []


def main():
    global SALIDA_LOG
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    ap.add_argument('serie', help='carpeta de la serie (o el zip, con --solo-sustituir)')
    ap.add_argument('--formato', choices=('temporadas', 'completa'), default='temporadas')
    ap.add_argument('--simula', action='store_true', help='dice qué haría, sin escribir nada')
    ap.add_argument('--json', action='store_true', help='con --simula: el plan en JSON (para la web)')
    ap.add_argument('--sin-verificar', action='store_true', help='no relee los zips (no recomendado)')
    ap.add_argument('--borrar-originales', action='store_true',
                    help='tras verificar, monta el zip en la ruta original y borra el original')
    ap.add_argument('--solo-sustituir', action='store_true',
                    help='SERIE es un zip ya hecho: cambia la carpeta original por él (sin comprimir)')
    ap.add_argument('--por-capitulos', action='store_true',
                    help='con --solo-sustituir: vale aunque no sean los mismos ficheros si el zip tiene todos los capítulos')
    ap.add_argument('--comprueba', action='store_true',
                    help='con --solo-sustituir: solo compara (JSON en stdout), sin cambiar nada')
    ap.add_argument('--progreso', help='fichero JSON con el avance (para la GUI)')
    ap.add_argument('--zipmount', default='/usr/local/emhttp/plugins/zipmount/scripts/zipmount.sh')
    a = ap.parse_args()
    if a.json or a.comprueba:
        SALIDA_LOG = sys.stderr
    global SUFIJO_UNICO, LOG_ZM
    if os.path.isfile(a.zipmount):
        r = subprocess.run(['bash', a.zipmount, 'cfg'], capture_output=True, text=True)
        x = re.search(r'^SUFIJO_UNICO=(.+)$', r.stdout, re.M)
        if x and x.group(1).strip():
            SUFIJO_UNICO = x.group(1).strip()
        x = re.search(r'^LOG=(.+)$', r.stdout, re.M)
        if x and x.group(1).strip():
            LOG_ZM = x.group(1).strip().strip("'\"")

    if a.solo_sustituir:
        return solo_sustituir(a.serie, a.zipmount, 'capitulos' if a.por_capitulos else 'identico', a.comprueba)
    serie = os.path.abspath(a.serie.rstrip('/'))
    if not os.path.isdir(serie):
        ap.error(f'no es una carpeta: {serie}')
    if a.borrar_originales and a.sin_verificar:
        ap.error('--borrar-originales exige verificar')
    if a.borrar_originales and not os.path.isfile(a.zipmount):
        ap.error(f'--borrar-originales necesita zipmount.sh: no está en {a.zipmount}')
    if not os.path.isfile(a.zipmount):
        log(m('p_sin_zipmount', a.zipmount))

    res, pendientes = plan(serie, a.formato, a.zipmount)
    if a.simula and a.json:
        print(json.dumps(res, ensure_ascii=False))
        return res['salida']
    if res['sueltos'] and a.formato == 'temporadas':
        log(m('p_fuera', ', '.join(res['sueltos'])))
    for x in res['saltados']:
        log(m('p_existe' if x['motivo'] == 'existe' else 'p_vacia', os.path.basename(x['zip'])))
    for z in res['zips']:
        log(m('p_plan', os.path.relpath(z['carpeta'], os.path.dirname(serie)), os.path.basename(z['zip']),
              z['ficheros'], humano(z['tamano'])) + (m('p_reusa', ', '.join(z['reusa'])) if z['reusa'] else ''))
    if res['error']:
        log(m('p_error', res['error']))
        return res['salida']
    if res['aviso'] == 'ya_por_temporadas':
        log(m('p_ya_temporadas'))
        return 0
    if not pendientes:
        log(m('p_nada'))
        return 0
    log(m('p_total', humano(res['total']), humano(res['mayor']), humano(res['libre'])))
    if a.simula:
        return 0
    if a.borrar_originales:   # mejor saberlo antes de pasar minutos escribiendo
        for t in pendientes:
            for punto, _ in t.get('previos', []):
                if ocupado(punto):
                    log(m('p_en_uso', punto))
                    return 1
    total_datos = res['total']

    prog = Progreso(a.progreso, serie, total_datos * (1 if a.sin_verificar else 2), total_datos)
    parcial_actual = []

    def al_cancelar(sig, _):
        raise Cancelado()
    signal.signal(signal.SIGTERM, al_cancelar)
    signal.signal(signal.SIGINT, al_cancelar)

    try:
        for t in pendientes:
            tipo, destino, carpeta, tam = t['tipo'], t['destino'], t['carpeta'], t['tamano']
            d, f = os.path.split(destino)
            parcial = os.path.join(d, f'.{f}.parcial')
            parcial_actual[:] = [parcial]
            prog.fase = os.path.basename(carpeta)
            log(m('p_escribiendo', f))
            t0 = time.time()
            if tipo == 'completa':
                escribe_completa(parcial, os.path.basename(serie), t['temporadas'], t['sueltos_f'], prog)
            else:
                escribe_zip(parcial, t['ficheros'], prog)
            log(m('p_escrito', f'{time.time() - t0:.0f}', humano(tam / max(time.time() - t0, .001))))
            if not a.sin_verificar:
                prog.fase = f'verificando {os.path.basename(carpeta)}'
                t0 = time.time()
                if tipo == 'completa':
                    verifica_completa(parcial, os.path.basename(serie), t['temporadas'], t['sueltos_f'], prog)
                else:
                    verifica_zip(parcial, t['ficheros'], prog)
                log(m('p_verificado', f'{time.time() - t0:.0f}'))
            os.replace(parcial, destino)
            parcial_actual.clear()
            if a.borrar_originales:
                if tipo == 'completa':
                    sustituye(carpeta, destino, a.zipmount, t['ignora'], t['esperado'], t['previos'], t['extras'],
                              automatico=True)
                else:
                    sustituye(carpeta, destino, a.zipmount, automatico=True)
        prog.escribe('hecho', forzar=True)
        log(m('p_hecho'))
        return 0
    except Cancelado:
        log(m('p_cancelado'))
        prog.escribe('cancelado', forzar=True)
        return 130
    except Exception as e:
        log(m('p_error', e))
        prog.escribe('error', forzar=True)
        return 1
    finally:
        for p in parcial_actual:
            if os.path.exists(p):
                os.remove(p)
                log(m('p_parcial_borrado', os.path.basename(p)))


if __name__ == '__main__':
    sys.exit(main())
