# zipmount — archives as folders on unRAID

*[Versión en castellano: LEEME.md](LEEME.md)*

zipmount is an unRAID plugin that mounts archives (zip, rar, 7z, tar…) as ordinary,
read-only folders, so any container — typically a media server such as Plex, Jellyfin or
Emby — sees their contents as if they were never compressed. It can also **create** those
archives for you, and swap a folder for its archive without the folder ever being empty.

The typical use is a TV-show library: one file per show or per season instead of hundreds of
episode files, with the media server still seeing `Show/Season/Episode.mkv`.

| On disk | What containers see |
|---|---|
| `Shows/My Show COMPLETE.zip` (with `My Show T1.zip`, `My Show T2.zip`… inside) | `Shows/My Show/T1/…`, `Shows/My Show/T2/…` |
| `Shows/My Show/My Show T1.zip` | `Shows/My Show/T1/…` |
| `Docs/Planet.tar` | `Docs/Planet/…` |

Mounting is done with [ratarmount](https://github.com/mxmlnkn/ratarmount) (FUSE), which indexes
each archive once and then seeks inside it directly: playback and skipping behave like plain
files as long as the archive is **not compressed** (zip "stored" / `zip -0`, `rar -m0`, plain tar).
Video does not shrink when compressed anyway.

## Features

- **Watched folders**: every archive found in them is mounted in a folder next to it, named
  after the archive (configurable words such as `COMPLETE` are removed). New, changed and
  deleted archives are picked up by a scan every 5 minutes; half-copied files are never mounted.
- **Nested archives**: a single zip holding one zip per season shows each season as a folder.
- **Containers**: the containers using those folders are started only after everything is
  mounted (in the order you choose) and are stopped before unmounting when the array stops.
  The plugin warns if one of them still has unRAID autostart on, or a volume without
  *Slave* propagation (needed to see the mounts).
- **Compress**: turns a folder into one zip per season or a single zip, uncompressed, with
  UTF-8 names, in a persistent queue with progress, verification (names, sizes, CRC) and cancel.
- **Gapless replace**: the archive is mounted *on top of* the original folder, compared with
  it, and only then the files underneath are deleted. A media server scanning at that moment
  never sees the folder empty, so it does not drop the show and its watch history.
  If the files differ (for example a new, better version of the same episodes), the plugin
  compares episodes instead (`T1/01`, `1x01`, `S01E01`… are the same episode) and asks
  before deleting anything; the details of any mismatch go to the log.
- **Manual mounts** of any archive anywhere under `/mnt`, and per-archive exclusions.
- Web UI in English and Spanish (it follows the unRAID language), with help on every option.

## Requirements

- unRAID 6.12 or later, x86_64.
- For each container that must see the mounts: the volume mapping the watched folder set to
  **Read/Write - Slave** or **Read Only - Slave** (edit the container → the volume → *Access mode*).
- Plex: turn off *Settings → Library → Empty trash automatically after every scan*, so a
  temporarily unavailable archive (array stopped, archive being replaced) never removes items.

## Installation

*Plugins → Install Plugin*, paste:

```
https://github.com/maximpedraza0/zipmount/raw/main/plugin/zipmount.plg
```

Then open *Utilities → zipmount*:

1. **Folders**: add the folder(s) to watch (e.g. `/mnt/user/media/Shows`).
2. **Containers**: check the list of containers that will be started after mounting. Turn off
   their unRAID autostart (the *Status* tab has a button for it); zipmount starts them.
3. **Status**: shows what is mounted, conflicts and the state of each container.

The plugin downloads ratarmount 1.3.0 (official AppImage, checked by SHA-256) and keeps it on
the flash drive; on every boot it is extracted to RAM, because running it from the array is
much slower.

## Making archives

The easiest way is the **Compress** tab: choose a folder (one of the watched ones, or any folder
under `/mnt`, such as a temporary one), a format and whether to delete the originals:

- **One zip per season**: `My Show/T1/` → `My Show/My Show T1.zip`, mounted back on `My Show/T1/`.
  Adding a season later only means a new zip.
- **Single zip**: `My Show/` → `My Show COMPLETE.zip` next to it, with one zip per season inside;
  seasons that are already zipped are copied as they are, not recompressed.

Season folders are recognised by name (`T1`, `S1`, `Season 1`, `Temporada 1`…). Any other files
(posters, extras) go into the single zip, or stay outside with the per-season format.

By hand, the same result: `zip -0 -r "My Show T1.zip" T1` (`-0` = stored). Info-ZIP on Linux
writes UTF-8 names without the UTF-8 flag; zipmount's ratarmount is patched to read them right.

## Naming rules

- Mount folder = archive name without extension, without the *words to remove* and without the
  name of the parent folder in front (`My Show/My Show T1.zip` → `My Show/T1`).
- The single-zip suffix (`COMPLETE` by default, configurable) is always removed.
- Season zips inside a single zip can be shown as `Season {n}` instead of `T1` (per folder).
- If the target folder already exists and is not empty, the archive is not mounted: *Status*
  shows a conflict and offers **Replace folder**.

## Files

| Path | Contents |
|---|---|
| `/boot/config/plugins/zipmount/zipmount.cfg` | settings (written by the web UI) |
| `/boot/config/plugins/zipmount/cola/` | compression queue and history (survives reboots) |
| `/mnt/user/appdata/zipmount/indices/` | ratarmount indexes |
| `.NAME.estado` next to each archive | mount state |
| `/var/log/zipmount.log` | log (also in the *Log* tab); warnings go to unRAID notifications |

Command line (on the server): `bash /usr/local/emhttp/plugins/zipmount/scripts/zipmount.sh simula`
shows what a scan would do without touching anything (`escanea`, `arranque`, `para`, `lista`…).

## Uninstall

*Plugins → zipmount → Remove*. The containers using the mounts are stopped and everything is
unmounted; settings stay on the flash drive in `/boot/config/plugins/zipmount/`. Archives are
never touched. Turn the containers' autostart back on in the *Docker* tab if you want it.

## Development

```
plugin/src/          the plugin tree (pages, PHP, scripts, event hooks)
plugin/zipmount.plg.in
plugin/build.sh      builds dist/zipmount-VERSION.tgz and zipmount.plg
plugin/deploy.sh    build + checks on a test server + install (server in plugin/deploy.conf)
```

## Support

Forum thread: https://forums.unraid.net/topic/201682/ · bugs: [GitHub issues](https://github.com/maximpedraza0/zipmount/issues). Please attach `/var/log/zipmount.log` (also in the Log tab).

## Credits and licence

- [ratarmount](https://github.com/mxmlnkn/ratarmount) by Maximilian Knespel (MIT).
- zipmount: see [LICENSE](LICENSE).
