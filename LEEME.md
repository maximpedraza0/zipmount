# zipmount — comprimidos como carpetas en unRAID

*[English version: README.md](README.md)*

zipmount es un plugin de unRAID que monta comprimidos (zip, rar, 7z, tar…) como carpetas
normales de solo lectura, de modo que cualquier contenedor —normalmente un servidor
multimedia como Plex, Jellyfin o Emby— ve su contenido como si nunca se hubiera comprimido.
También sabe **crear** esos comprimidos y cambiar una carpeta por su comprimido sin que la
carpeta llegue a estar vacía.

El uso típico es una biblioteca de series: un fichero por serie o por temporada en vez de
cientos de capítulos sueltos, y el servidor multimedia sigue viendo `Serie/Temporada/Capítulo.mkv`.

| En el disco | Lo que ven los contenedores |
|---|---|
| `Series/Mi Serie COMPLETE.zip` (con `Mi Serie T1.zip`, `Mi Serie T2.zip`… dentro) | `Series/Mi Serie/T1/…`, `Series/Mi Serie/T2/…` |
| `Series/Mi Serie/Mi Serie T1.zip` | `Series/Mi Serie/T1/…` |
| `Docus/Planeta.tar` | `Docus/Planeta/…` |

El montaje lo hace [ratarmount](https://github.com/mxmlnkn/ratarmount) (FUSE), que indexa cada
comprimido una vez y luego salta directamente dentro de él: reproducir y avanzar va como con
ficheros normales siempre que el comprimido **no esté comprimido** (zip «stored» / `zip -0`,
`rar -m0`, tar sin comprimir). El vídeo tampoco ocupa menos al comprimirlo.

## Qué hace

- **Carpetas vigiladas**: cada comprimido que haya en ellas se monta en una carpeta a su lado,
  con el nombre del comprimido (quitando palabras configurables como `COMPLETE`). Un escaneo
  cada 5 minutos recoge los nuevos, los cambiados y los borrados; nunca monta un fichero a
  medio copiar.
- **Comprimidos anidados**: un zip único con un zip por temporada enseña cada temporada como carpeta.
- **Contenedores**: los que usan esas carpetas se arrancan solo cuando todo está montado (en el
  orden que elijas) y se paran antes de desmontar al parar el array. El plugin avisa si alguno
  tiene aún el autoarranque de unRAID o un volumen sin propagación *Slave* (necesaria para ver
  los montajes).
- **Comprimir**: convierte una carpeta en un zip por temporada o en un zip único, sin compresión
  y con nombres UTF-8, en una cola persistente con progreso, verificación (nombres, tamaños y
  CRC) y cancelación.
- **Sustituir sin hueco**: el comprimido se monta *encima* de la carpeta original, se compara con
  ella y solo entonces se borra lo de debajo. Un servidor multimedia que escanee en ese momento
  nunca ve la carpeta vacía, así que no quita la serie ni lo visto. Si los ficheros son distintos
  (por ejemplo otra versión mejor de los mismos capítulos), compara por capítulos (`T1/01`,
  `1x01`, `S01E01`… son el mismo) y pregunta antes de borrar nada; el detalle de lo que no
  coincide va al log.
- **Montajes manuales** de cualquier comprimido bajo `/mnt`, y exclusiones por comprimido.
- Web en inglés y castellano (sigue el idioma de unRAID), con ayuda en cada opción.

## Requisitos

- unRAID 6.12 o posterior, x86_64.
- En cada contenedor que deba ver los montajes: el volumen de la carpeta vigilada en
  **Read/Write - Slave** o **Read Only - Slave** (editar el contenedor → el volumen → *Access mode*).
- Plex: desactivar *Ajustes → Biblioteca → Vaciar la papelera automáticamente después de cada
  análisis*, para que un comprimido no disponible un momento (array parado, comprimido
  sustituyéndose) nunca borre elementos.

## Instalación

*Plugins → Install Plugin*, y pegar:

```
https://github.com/maximpedraza0/zipmount/raw/main/plugin/zipmount.plg
```

Después, en *Utilities → zipmount*:

1. **Folders**: añadir la carpeta o carpetas a vigilar (p. ej. `/mnt/user/media/Series`).
2. **Containers**: revisar qué contenedores se arrancarán tras montar. Quitarles el autoarranque
   de unRAID (la pestaña *Status* tiene un botón para ello): los arranca zipmount.
3. **Status**: qué está montado, los conflictos y el estado de cada contenedor.

El plugin descarga ratarmount 1.3.0 (AppImage oficial, comprobado por SHA-256) y lo guarda en el
USB; en cada arranque lo extrae a RAM, porque ejecutarlo desde el array es mucho más lento.

## Crear los comprimidos

Lo más fácil es la pestaña **Compress**: elegir una carpeta (una de las vigiladas o cualquiera
bajo `/mnt`, como una temporal), el formato y si se borran los originales:

- **Un zip por temporada**: `Mi Serie/T1/` → `Mi Serie/Mi Serie T1.zip`, que se monta de nuevo en
  `Mi Serie/T1/`. Añadir una temporada después es solo un zip más.
- **Zip único**: `Mi Serie/` → `Mi Serie COMPLETE.zip` a su lado, con un zip por temporada dentro;
  las temporadas que ya están en zip se copian tal cual, sin recomprimir.

Las carpetas de temporada se reconocen por el nombre (`T1`, `S1`, `Season 1`, `Temporada 1`…).
Los demás ficheros (pósters, extras) van dentro del zip único, o se quedan fuera con el formato
por temporadas.

A mano se consigue lo mismo con `zip -0 -r "Mi Serie T1.zip" T1` (`-0` = sin compresión). Info-ZIP
en Linux guarda los nombres en UTF-8 sin la marca UTF-8; el ratarmount de zipmount lleva un parche
para leerlos bien.

## Reglas de nombres

- Carpeta de montaje = nombre del comprimido sin extensión, sin las *palabras a quitar* y sin el
  nombre de la carpeta padre delante (`Mi Serie/Mi Serie T1.zip` → `Mi Serie/T1`).
- El sufijo del zip único (`COMPLETE` por defecto, configurable) se quita siempre.
- Los zips de temporada dentro de un zip único pueden verse como `Season {n}` en vez de `T1` (por carpeta).
- Si la carpeta de destino ya existe y no está vacía, no se monta: *Status* muestra un conflicto
  y ofrece **Replace folder**.

## Ficheros

| Ruta | Contenido |
|---|---|
| `/boot/config/plugins/zipmount/zipmount.cfg` | configuración (la escribe la web) |
| `/boot/config/plugins/zipmount/cola/` | cola de compresión e historial (sobrevive a los reinicios) |
| `/mnt/user/appdata/zipmount/indices/` | índices de ratarmount |
| `.NOMBRE.estado` junto a cada comprimido | estado del montaje |
| `/var/log/zipmount.log` | log (también en la pestaña *Log*); los avisos van a las notificaciones de unRAID |

Por línea de órdenes (en el servidor): `bash /usr/local/emhttp/plugins/zipmount/scripts/zipmount.sh simula`
dice qué haría un escaneo sin tocar nada (`escanea`, `arranque`, `para`, `lista`…).

## Desinstalar

*Plugins → zipmount → Remove*. Se paran los contenedores que usan los montajes y se desmonta
todo; la configuración se queda en el USB, en `/boot/config/plugins/zipmount/`. Los comprimidos
no se tocan nunca. Si quieres, vuelve a poner el autoarranque de los contenedores en la pestaña *Docker*.

## Desarrollo

```
plugin/src/          el árbol del plugin (páginas, PHP, scripts, eventos)
plugin/zipmount.plg.in
plugin/build.sh      genera dist/zipmount-VERSIÓN.tgz y zipmount.plg
plugin/deploy.sh    genera + comprobaciones en un servidor de pruebas + instala (servidor en plugin/deploy.conf)
```

## Soporte

Hilo del foro: https://forums.unraid.net/topic/201682/ · errores: [issues de GitHub](https://github.com/maximpedraza0/zipmount/issues). Adjunta `/var/log/zipmount.log` (también en la pestaña Log).

## Créditos y licencia

- [ratarmount](https://github.com/mxmlnkn/ratarmount), de Maximilian Knespel (MIT).
- zipmount: ver [LICENSE](LICENSE).
