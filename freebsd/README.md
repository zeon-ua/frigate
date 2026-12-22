# Frigate on FreeBSD without Docker

This directory runs Frigate on FreeBSD (bare metal or a VNET jail) without
Docker or the Linux compatibility layer. It covers a first run: OpenVINO on the
CPU as the detector, ffmpeg, go2rtc and nginx from ports, and four rc.d
scripts in place of the image's s6 services.

Status: written and checked on Linux only. Nothing here has been run on
FreeBSD yet; see "Not tested yet" at the end.

## What is here

| Path | Replaces in the image |
| --- | --- |
| `frigate-jail.sh` | `docker compose up`: builds a VNET jail and starts Frigate in it |
| `rc.d/frigate_prepare` | s6 `init-usermod`, `log-prepare`, `prepare` |
| `rc.d/frigate_go2rtc` + `libexec/go2rtc-run` | s6 `go2rtc`, `go2rtc-healthcheck` (crashes only) |
| `rc.d/frigate` + `libexec/frigate-run` | s6 `frigate` |
| `rc.d/frigate_nginx` + `libexec/nginx-prepare` | s6 `nginx` (certsync is not ported) |
| `libexec/render_gotmpl.py` | `tempio`, for the two nginx templates |
| `libexec/run-as` | `s6-setuidgid` (exec as a user without forking) |
| `libexec/frigate-env.sh` | the Dockerfile's `ENV` lines, plus the rc.conf settings |
| `etc/newsyslog.conf.d/frigate.conf` | s6-log rotation |
| `requirements-pip.txt` | the pure-Python part of `docker/main/requirements-wheels.txt` |

The Python app reads these environment variables, which the scripts set from
rc.conf. Each defaults to the path in the Docker image.

| Variable | Image default | FreeBSD default here |
| --- | --- | --- |
| `FRIGATE_INSTALL_DIR` | `/opt/frigate` | `/usr/local/frigate` |
| `FRIGATE_CONFIG_DIR` | `/config` | `/var/db/frigate` |
| `FRIGATE_SHM_DIR` | `/dev/shm` | `/var/run/frigate` |
| `FRIGATE_LOG_DIR` | `$FRIGATE_SHM_DIR/logs` | `/var/log/frigate` |
| `FRIGATE_MODEL_DIR` | `/` | `/usr/local/share/frigate/models` |
| `FRIGATE_FFMPEG_DIR` | unset (`/usr/lib/ffmpeg/<version>`) | `/usr/local` |
| `FRIGATE_SQLITE_VEC_PATH` | unset (`/usr/local/lib/vec0`) | unset: the sqlite-vec Python package is found |

`/media/frigate` and `/tmp/cache` stay fixed, because the web UI builds
thumbnail URLs and storage stats from those exact paths. Mount datasets there.

On FreeBSD, POSIX shared memory is kernel backed and not a file in a
directory, so `FRIGATE_SHM_DIR` only holds the generated go2rtc config, the
nginx cache and the stop marker. When that directory is on a normal disk,
Frigate uses `SHM_MAX_FRAMES` (default 50) frames per camera; set it lower if
RAM is tight.

## Jail quick start

`frigate-jail.sh` does everything below in a VNET jail and starts Frigate
with one camera. It uses base jail(8) only: a `jail.conf.d` file, an epair on
an existing bridge, a devfs ruleset in `/etc/devfs.rules`, and optionally ZFS
datasets for the recordings and the config.

```sh
fetch https://raw.githubusercontent.com/zeon-ua/frigate/freebsd/first-run/freebsd/frigate-jail.sh
chmod +x frigate-jail.sh
CAMERA_URL='rtsp://user:pass@192.0.2.10:554/stream1' ./frigate-jail.sh create
```

The settings are at the top of the script: jail name, root and dataset,
bridge, epair unit, `JAIL_IP` (DHCP or static with `JAIL_GW`), IPv6, devfs
ruleset number, `ENABLE_DRI` for `/dev/dri` and VA-API, the pkg branch, the
repository and branch, and the camera. Override them in the environment or in
a file passed with `-f`. The bridge must already exist with your LAN
interface in it.

What `create` does, in order:

1. Creates `zroot/jails/frigate` at `/usr/local/jails/frigate`, with child
   datasets mounted at the jail's `/media/frigate` (recordsize 1M) and
   `/var/db/frigate`.
2. Extracts `base.txz` for the host's release (or `BASE_TXZ`).
3. Writes `/etc/devfs.rules` ruleset 50 (the vnet jail rules, plus bpf for
   DHCP and `dri`/`drm` with `ENABLE_DRI=yes`) and
   `/etc/jail.conf.d/frigate.conf` with a tmpfs at `/tmp/cache`, then starts
   the jail.
4. Inside the jail: sets the pkg branch (latest by default), checks every
   package exists in the repo and stops with a list if any is missing,
   installs them, adds the users, clones this branch to `/usr/local/frigate`,
   builds the venv and the web UI, takes the OpenVINO model from the
   published image with skopeo, installs the rc.d scripts and writes a
   `config.yml` for the camera through go2rtc, with recording on.
5. Runs a self-test (imports, OpenVINO compiling the model, sqlite-vec through
   pysqlite3, POSIX shared memory as frigate, the `chroot -u` drop, and
   whether psutil sees the segment an ffmpeg running as frigate is writing in
   `/tmp/cache`), starts the four services, waits for the API and prints the
   admin password.

Other commands: `update` pulls the branch and restarts, `selftest`,
`restart`, `status`, and `collect`, which writes a tarball with the logs, the
self-test, package versions and the config with camera passwords masked.

The web UI build needs node22 and a few GB of RAM. To skip it, build
`web/dist` anywhere (see step 5 below) and pass `WEB_UI=/path/to/dist`. The
model step copies the whole Frigate image (about 2 GB) once; `MODELS=/path`
takes a directory with `openvino-model/` instead.

## Install

Run as root. Package names below are for Python 3.12; check them with
`pkg search` on your branch, and build what is missing with poudriere.

1. Packages (the same list `frigate-jail.sh` installs):

   ```sh
   pkg install python312 py312-sqlite3 sqlite3 py312-pip git-lite ca_root_nss \
       pkgconf ffmpeg go2rtc nginx-full openvino opencv py312-numpy \
       py312-onnxruntime py312-scipy py312-psutil py312-pydantic2 \
       py312-cryptography py312-pyzmq py312-setproctitle py312-uvloop \
       py312-httptools py312-watchfiles py312-websockets py312-httpx \
       py312-jiter py312-pyyaml py312-aiohttp py312-tokenizers \
       py312-safetensors py312-huggingface-hub py312-tqdm py312-shapely \
       py312-rapidfuzz py312-pyclipper py312-netifaces py312-regex py312-lxml \
       py312-pandas py312-librosa py312-soundfile py312-pillow py312-sqlite-vec
   ```

   transformers comes from pip instead of misc/py-transformers, which pulls
   in pytorch. The compiled pip dependencies (jiter, websockets, httptools and
   so on) are listed here so pip does not build them.

   OpenCV needs its PYTHON option, and Frigate's nginx config needs the vod
   module (on by default in www/nginx-full). Frigate patches vod in the image
   (MAX_CLIPS 128 to 1080, and a forced return in
   `avc_hevc_parser_rbsp_trailing_bits`); without those patches long
   recordings may not play. Add them in a poudriere overlay as
   `www/nginx-module-vod/files/patch-*`, copied from
   `docker/main/build_nginx.sh`.

2. Users and groups. Frigate needs `video` for VAAPI later; go2rtc only
   traverses the config dir:

   ```sh
   pw groupadd frigate-data
   pw useradd -n frigate -c Frigate -d /var/db/frigate -s /usr/sbin/nologin -G video,frigate-data
   pw useradd -n go2rtc -c go2rtc -d /nonexistent -s /usr/sbin/nologin -G frigate-data
   ```

3. The code, from this fork:

   ```sh
   git clone -b freebsd/first-run https://github.com/zeon-ua/frigate.git /usr/local/frigate
   cd /usr/local/frigate
   echo "VERSION = \"0.19.0-$(git rev-parse --short HEAD)\"" > frigate/version.py
   ```

4. The Python venv, on top of the ports. pysqlite3 is built against the
   system SQLite, so its SQLite version equals the one Python's `sqlite3`
   links and peewee picks it; that is what lets sqlite-vec load, since
   FreeBSD's `sqlite3` module cannot load extensions:

   ```sh
   python3.12 -m venv --system-site-packages venv
   CFLAGS=-I/usr/local/include LDFLAGS=-L/usr/local/lib \
       venv/bin/pip install --no-binary pysqlite3 -r freebsd/requirements-pip.txt
   ```

5. The web UI, with www/node22 here or on any machine (the output does not
   depend on the platform):

   ```sh
   cd web && npm ci && npm run build \
       && mv dist/BASE_PATH/monacoeditorwork/* dist/assets/ \
       && rm -rf dist/BASE_PATH && cd ..
   ```

6. The default models, taken from the published image with
   sysutils/skopeo instead of converted on FreeBSD:

   ```sh
   skopeo copy docker://ghcr.io/blakeblackshear/frigate:<tag> dir:/tmp/frigate-img
   ```

   Unpack the layers and copy `/openvino-model/`, `/labelmap.txt`,
   `/labelmap/`, `/audio-labelmap.txt` and `/cpu_audio_model.tflite` into
   `/usr/local/share/frigate/models/`.

7. Storage. Recordings on their own dataset, the cache on a tmpfs:

   ```sh
   zfs create -o mountpoint=/media/frigate -o recordsize=1M -o atime=off zroot/frigate
   chown frigate /media/frigate
   echo 'tmpfs /tmp/cache tmpfs rw,mode=750,size=1g 0 0' >> /etc/fstab
   mkdir -p /tmp/cache && mount /tmp/cache
   ```

8. Services and log rotation:

   ```sh
   install -m 555 freebsd/rc.d/* /usr/local/etc/rc.d/
   install -m 644 freebsd/etc/newsyslog.conf.d/frigate.conf /usr/local/etc/newsyslog.conf.d/
   sysrc frigate_enable=YES
   service frigate_prepare start
   ```

   Put a `config.yml` in `/var/db/frigate` (see below), then start the rest
   in order:

   ```sh
   service frigate_go2rtc start && service frigate start && service frigate_nginx start
   ```

   The rc.d scripts run the helpers from `${frigate_install_dir}/freebsd/libexec`,
   so a `git pull` updates them. Other settings are in `etc/rc.conf.sample`.

## First-run config

```yaml
mqtt:
  enabled: false

models:
  - devices:
      - openvino:CPU   # uses the default model from FRIGATE_MODEL_DIR

networking:
  listen:
    internal: 127.0.0.1:5000   # unauthenticated listener

go2rtc:
  api:
    listen: 127.0.0.1:1984     # go2rtc listens on every address otherwise

audio:
  enabled: false
semantic_search:
  enabled: false
face_recognition:
  enabled: false
lpr:
  enabled: false
```

The UI is on port 8971 (TLS, with login). Frigate's API on 5001, the MQTT
websocket on 5002 and jsmpeg on 8082 bind 127.0.0.1 and trust headers nginx
sets, so in a jail use VNET: a non-VNET jail maps 127.0.0.1 to the jail's own
address.

## How restarts work

- Each service runs under `daemon -r`, which restarts it when it exits.
- The UI's restart button and a config save make Frigate exit. In Docker that
  restarts the container; here `frigate-run` notices the restart and kills
  go2rtc, whose wrapper regenerates `go2rtc.yaml` from Frigate's config when
  daemon(8) starts it again.
- `service frigate restart` alone does not regenerate the go2rtc config; run
  `service frigate_go2rtc restart` too.
- After a certificate renewal, run `service frigate_nginx restart` from your
  ACME client's deploy hook.

## What does not work yet

- Audio detection, bird and custom classification, and the cpu and edgetpu
  detectors need a TFLite runtime, which has no FreeBSD build. Frigate starts
  without one and those features log an error when used.
- Audio transcription needs sherpa-onnx (or faster-whisper), which has no
  FreeBSD build.
- Per-process CPU and memory, GPU stats and bandwidth stats read Linux
  `/proc` and `/sys`, so the System page shows less.
- PCIe Coral, CUDA, TensorRT, ROCm and the other vendor detectors.

## Not tested yet

Nothing in this directory has run on FreeBSD. In rough order of risk:

- whether `psutil.Process.open_files()` lists the segments ffmpeg is writing
  in `/tmp/cache`; if it does not, the recorder can move a segment that is
  still being written
- `chroot -u -g -G` as the privilege drop in `run-as`, and daemon(8) with
  `-r -H -P -p -o` and rc.subr's handling of the supervisor pid
- nginx from www/nginx-full with the generated config (`load_module` path,
  `aio threads`, the vod directives)
- Frigate's ffmpeg presets with ffmpeg 9 from ports
- numpy 2 from ports with norfair and the other pip packages
- pysqlite3 built against the system SQLite, and whether databases/sqlite3
  allows extension loading
- `frigate-jail.sh` as a whole: the epair and bridge lines in
  `jail.conf`, the tmpfs `mount` line, the devfs ruleset, the pkg repo
  override on 15.x (`FreeBSD-ports`), skopeo's `--override-os linux`, bsdtar
  `--include` on image layers, and the node22 web build
