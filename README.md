# PAT Signage (DSM) — Digital Signage Display System

Edge-device firmware for **PAT digital signage** (DSM). It runs on a display node
(e.g. Raspberry Pi + HDMI screen), receives media tasks from the
`Dashobard-DSM` backend over MQTT, plays them on a schedule, and renders flood
**alerts** immediately when a sensor crosses a threshold.

Built on Django + paho-mqtt, managed by [uv](https://docs.astral.sh/uv/), and
driven by the `pat-sig` CLI (mirrors the `pat-smart` sensor firmware).

---

## Architecture

```
Dashobard-DSM (backend)                         PAT Signage device (this)
  pat-sig/{deviceId}/data    ──MQTT──▶  download media (preload, no playback)
  pat-sig/{deviceId}/alert   ──MQTT──▶  play NOW / clear  (override the screen)
  pat-sig/{deviceId}/status  ──MQTT──▶  status commands (SKIPING, ARCHIVED, ...)
  pat-sig/{deviceId}/action  ◀──MQTT──  device reports (downloaded/playing/
                                        requeue/completed) — durable outbox
```

- **Scheduler** plays `PUBLICRELATION` tasks inside their daily date/time window.
- **Alerts** (`ALERTHIGHT/MEDIUM/LOW`) take over the screen the moment `/alert`
  arrives and block PR tasks until cleared (priority gate, survives reboot).
- **Store-and-forward**: every report is persisted (`outbox_report`) and resent
  when the broker/backend comes back — nothing is lost on outage.

---

## Requirements

- Python ≥ 3.9 (Django 4.2 LTS); `scripts/install.sh` runs it on Python ≥ 3.11
  and provisions 3.11 when the system has none
- [uv](https://docs.astral.sh/uv/) (development)
- An MQTT broker reachable from the device (VerneMQ)
- Linux with systemd (for service install)

---

## Quick start

```bash
# one-shot installer on the device (system deps incl. Chromium, ffmpeg/wf-recorder + pat-sig)
curl -fsSL https://raw.githubusercontent.com/TheOpenSoft-Ltd/Dashboard-PAT-Signage/main/scripts/install.sh | bash
```

Or, from a checkout of this repo:

```bash
./scripts/install.sh
```

The installer installs the **current code of the `main` branch** by default.
`--ref <branch|tag|commit>` installs another ref; `--version vX.Y.Z` installs a
published GitHub release asset instead (the only release, v0.1.0, is far
behind `main`). The installed source and commit are recorded in
`~/.config/pat-sig/install-source`.

The device settings are asked on the terminal, also under `curl | bash`. For an
unattended install, set them in the environment and pass `--non-interactive`:

```bash
PAT_SIG_DEVICE_ID=PAT-DXXXXX PAT_SIG_DSM_ID=<uuid> \
PAT_SIG_MQTT_BROKER=<broker-host> PAT_SIG_MQTT_TLS_ENABLED=true \
PAT_SIG_MQTT_TLS_CA_CERTS=/home/<user>/.config/pat-sig/dsm/certs/ca.crt \
PAT_SIG_MQTT_TLS_CERTFILE=/home/<user>/.config/pat-sig/dsm/certs/client.crt \
PAT_SIG_MQTT_TLS_KEYFILE=/home/<user>/.config/pat-sig/dsm/certs/client.key \
PAT_SIG_RTMP_URL=rtmp://<ingest-host>/<app>/<key> \
  ./scripts/install.sh --non-interactive
```

`./scripts/install.sh --help` lists every option and variable. An existing
`~/.config/pat-sig/dsm/.env` is kept as it is (the installer stops if its
`DEVICE_ID` is blank).

Or step by step (development checkout):

```bash
uv sync                 # install dependencies + the pat-sig entry point
uv run pat-sig init     # write .env (DEVICE_ID, DSM_ID, MQTT host/port/TLS, RTMP_URL)
uv run pat-sig install  # install the systemd service
uv run pat-sig start    # start it
uv run pat-sig status   # check it
```

---

## Building a sign board

**The usual process is to copy a working sign board** and then give the copy
its own identity (`DEVICE_ID`, `DSM_ID`, its own client certificate, its own
stream URL). A new board type cannot be a byte copy of an older one: a CM5
(Pi 5 class) board needs Debian 12 (bookworm) or later, while older boards run
Debian 11 (bullseye) with X11. For those, use `scripts/install.sh` on a fresh
Raspberry Pi OS (desktop) image.

What `scripts/install.sh` does:

1. Asks for the device settings first (or reads them from `PAT_SIG_*`
   variables) and refuses a blank `DEVICE_ID`: a blank id subscribes the sign
   to every sign's topics.
2. Installs system packages: git, curl, Chromium (`chromium-browser` or
   `chromium`, whichever the release has), unclutter, ffmpeg, wf-recorder. A
   package the release does not have is skipped with a warning.
3. Provides Python ≥ 3.11 and pipx (via uv when the system has none).
4. Installs `pat-sig` from `main` (or `--ref` / `--version`) with pipx.
5. Copies the Django project to `~/.config/pat-sig/dsm` and writes the `.env`
   there (`DEVICE_ID`, `DSM_ID`, MQTT broker/port/TLS and certificate paths,
   `RTMP_URL`), readable by its owner only.
6. Creates the database (migrations).
7. Installs and enables the MQTT watchdog timer
   (`scripts/mqtt-watchdog/`: restarts `pat-sig` when it is stuck in the MQTT
   reconnect loop). `--no-watchdog` skips it.
8. Prints what does not work on the detected board / desktop session (see
   [CM5, Pi 5 and Wayland](#cm5-pi-5-and-wayland)).

Then run `pat-sig install` (systemd services: backend, kiosk, screen stream;
the stream runs through the progress-watchdog supervisor on X11) and
`pat-sig start`.

What it does **not** do:

- **Certificates**: the MQTT CA, client certificate and private key are not
  issued or copied. Put them on the board (e.g. under
  `~/.config/pat-sig/dsm/certs/`), make the key readable by its owner only,
  and point the `.env` at them with absolute paths.
- **Remote access / VPN**: not set up.
- **The LED controller's own settings**: the sign software only drives the
  HDMI output. Configure the LED controller separately, and **change the LED
  controller's factory access-point and admin password**.
- Desktop autologin and screen blanking are left to the OS image.

### CM5, Pi 5 and Wayland

Streaming works the same everywhere, with these limits on a Pi 5 class board
(e.g. CM5) and on a Wayland desktop (the bookworm default):

| | X11 (signs in service) | Wayland (bookworm default) |
|---|---|---|
| Screen capture | `ffmpeg x11grab` | `wf-recorder` |
| Stream progress watchdog (`stream_supervisor.py`: kills a frozen ffmpeg) | yes | **no**: X11-only; `stream.sh` runs without stall detection, a frozen stream is only restarted when the process exits |
| Mouse cursor hidden (`unclutter`) | yes | no |

| | Pi 4 / CM4 | Pi 5 / CM5 |
|---|---|---|
| Hardware H.264 encoder (`STREAM_ENCODER=h264_v4l2m2m`) | yes | **no**: the stream is encoded in software (`libx264`), which costs CPU; lower `STREAM_RESOLUTION` / `STREAM_FPS` / `STREAM_BITRATE` if the board runs hot |

On Raspberry Pi OS, `raspi-config` can switch the desktop to X11 (Advanced
Options > Wayland); re-run `pat-sig install` afterwards so the stream unit
uses the supervisor.

---

## CLI

| Command | Description |
|---|---|
| `pat-sig init` | Write device config `.env` (DEVICE_ID, DSM_ID, MQTT settings incl. TLS paths, RTMP_URL). On an installed package it needs the project copy that `scripts/install.sh` creates |
| `pat-sig run` | Run the display server (gunicorn, production). `--dev` uses Django's runserver; `--host`, `--port`, `--no-migrate` |
| `pat-sig install` | Install the `pat-sig` backend, `pat-sig-kiosk` (Chrome) **and** `pat-sig-stream` (RTMP) systemd services (`--host`, `--port`, `--no-kiosk`, `--no-stream`, `--no-stream-supervisor`) |
| `pat-sig list` | Show DSM tasks from the local DB as a table (`--status`, `--type`, `-n/--limit`) |
| `pat-sig start` | Start all services (backend + kiosk + stream) |
| `pat-sig stop` | Stop all services |
| `pat-sig restart` | Restart all services |
| `pat-sig status [--kiosk\|--stream]` | Show service status (add `--kiosk`/`--stream` to target those) |
| `pat-sig logs [-f] [--kiosk\|--stream]` | Show service logs (journalctl) |
| `pat-sig uninstall` | Stop, disable and remove all services |

### Kiosk (Chrome fullscreen)

`pat-sig install` also installs **`pat-sig-kiosk.service`** which launches Google
Chrome / Chromium in `--kiosk` mode pointing at the local display server
(`http://localhost:{port}/`). It:

- waits for the backend to be reachable before starting (`ExecStartPre`),
- runs in the graphical session (`DISPLAY=:0`),
- restarts automatically if Chrome is closed.

Requires a desktop/X server on the device and `google-chrome-stable` or
`chromium`. Skip it with `pat-sig install --no-kiosk`.

### URL mode (a web page instead of media tasks)

Set `SIGN_PAGE_URL=https://…` in the device `.env` (installer:
`PAT_SIG_SIGN_PAGE_URL`) and the kiosk shows that page full screen instead of
media tasks. A sign in URL mode receives no tasks, so it runs **no MQTT client
and no scheduler** (an MQTT client with no broker would reconnect forever and
the MQTT watchdog would keep restarting `pat-sig`); no MQTT settings are asked.
The screen stream (`RTMP_URL`) works as in media mode.

- The page sits in a frame of the local home page. Every `SIGN_PAGE_CHECK_S`
  seconds the kiosk checks that the page's server answers; after
  `SIGN_PAGE_FAILS` failed checks in a row it shows the local default picture
  instead of a browser error page, and goes back to the page by itself once
  the server answers again.
- Optional heartbeat: when the page posts `{type: "sign-alive"}` to its parent
  (`window.parent.postMessage(...)`) at least every `SIGN_PAGE_HEARTBEAT_S`
  seconds, a page that loaded but froze is reloaded. `0` (default) = off.
- What covers the screen while the page cannot be reached:
  `SIGN_PAGE_FALLBACK` = blank (the built-in `default.png`), `black` (a dark
  screen), or the file name of an image in the sign's media folder
  (`~/.config/pat-sig/dsm/media/`), e.g. a picture that suits the page's own
  content. The built-in picture is a flood-warning banner, so a sign showing
  other content should set its own.
- The page must allow being framed: no `X-Frame-Options: DENY`, and a CSP
  `frame-ancestors` (if any) that allows the kiosk's local origin.
- A private host with its own certificate: put the base64 SHA-256 SPKI pin(s)
  of that certificate in `KIOSK_TRUST_SPKI` (comma-separated) and re-run
  `pat-sig install`. The kiosk launcher then trusts exactly that key
  (Chromium `--ignore-certificate-errors-spki-list`, which only works with
  `--user-data-dir`: the launcher uses a fresh profile on the per-user tmpfs).
  One way to compute a pin:
  `openssl s_client -connect <host>:443 -servername <host> </dev/null | openssl x509 -pubkey -noout | openssl pkey -pubin -outform der | openssl dgst -sha256 -binary | base64`
- The page URL (with any token in it) can be read by whoever can open the
  sign's local page (`pat-sig install --host`, default all addresses).

### Screen streaming (RTMP)

`pat-sig install` also installs **`pat-sig-stream.service`**, which captures the
live screen (what the kiosk shows) and pushes it to an RTMP server for remote
monitoring. The streamer (bundled `module/worker/stream.sh`) auto-detects the
graphical backend — X11 (Bullseye) via `ffmpeg x11grab`, Wayland (Bookworm on
Pi 4/5) via `wf-recorder` — and runs as the graphical-session user.

The capture tools (`ffmpeg` for X11, `wf-recorder` for Wayland) are installed
automatically by `scripts/install.sh`.

On an X11 (or not yet known) desktop session the unit runs the **stream
supervisor** (`module/worker/stream_supervisor.py`, installed to
`/usr/local/bin/pat-sig-stream-supervisor.py` and run by the system
`/usr/bin/python3`): the same ffmpeg command as `stream.sh`, plus a progress
watchdog that kills ffmpeg when its output clock stops (`STREAM_STALL_TTL`,
default 20 s) or never starts (`STREAM_START_TTL`, default 45 s). On a Wayland
session, without a system `python3`, or with `--no-stream-supervisor`, the unit
runs `stream.sh` directly (no stall detection). See
[CM5, Pi 5 and Wayland](#cm5-pi-5-and-wayland).

The service is installed **only when `RTMP_URL` is set in the device `.env`**
(otherwise it is skipped with a hint). The stream config is read from `.env` at
install time and baked into the unit, so set it before installing:

```bash
# 1. add the RTMP target (+ any tuning) to ~/.config/pat-sig/dsm/.env
echo 'RTMP_URL=rtmp://10.0.0.5/live/ps12' >> ~/.config/pat-sig/dsm/.env

# 2. (re-)install + start
pat-sig install
pat-sig start
pat-sig status --stream      # or: pat-sig logs --stream -f
```

Skip it with `pat-sig install --no-stream`. The `.env` keys (also honoured as
environment variables if you run the script directly):

| `.env` key | Default | Meaning |
|---|---|---|
| `RTMP_URL` | — | RTMP target, e.g. `rtmp://host/app/key` (required) |
| `STREAM_FPS` | `25` | Frames per second |
| `STREAM_RESOLUTION` | native | Scale to `WxH` (e.g. `1280x720`); empty = native |
| `STREAM_BITRATE` | `2500k` | Video bitrate |
| `STREAM_ENCODER` | `libx264` | `h264_v4l2m2m` = Pi hardware H.264 (Pi 4 and earlier; Pi 5 / CM5 has none) |
| `STREAM_AUDIO` | `silent` | `silent` (quiet AAC track) / `pulse` / `none` |

---

## Configuration

`scripts/install.sh` (or `pat-sig init`) writes `~/.config/pat-sig/dsm/.env`
on a device; in a development checkout `pat-sig init` writes
`src/pat_sig/module/dsm/.env`:

| Key | Example | Meaning |
|---|---|---|
| `DEVICE_ID` | `PAT-D1F5CBEF8D8` | Device id; defines the MQTT topic prefix `pat-sig/{DEVICE_ID}/…`. Must not be blank: a blank id subscribes to every sign's topics (`pat-sig/+/…`) |
| `DSM_ID` | `15ee984e-…` | The DSM (signage) UUID in the backend |
| `MQTT_BROKER` | `localhost` | Broker host |
| `MQTT_PORT` | `1883` | Broker port |
| `MQTT_TLS_ENABLED` | `false` | Enable TLS |
| `MQTT_TLS_CA_CERTS` | _(blank)_ | CA cert path; blank = system trust store |
| `MQTT_TLS_CERTFILE` | _(blank)_ | Client cert path (mutual-TLS; pair with key) |
| `MQTT_TLS_KEYFILE` | _(blank)_ | Client private-key path (mutual-TLS; pair with cert) |
| `RTMP_URL` | _(blank)_ | Screen-stream RTMP target; blank disables the stream service ([details](#screen-streaming-rtmp)) |
| `SIGN_PAGE_URL` | _(blank)_ | URL mode: the http(s) page the kiosk shows; blank = media tasks over MQTT ([details](#url-mode-a-web-page-instead-of-media-tasks)) |
| `SIGN_PAGE_CHECK_S` / `SIGN_PAGE_FAILS` | `15` / `2` | URL mode: seconds between reachability checks / failed checks before the fallback picture |
| `SIGN_PAGE_HEARTBEAT_S` | `0` | URL mode: reload the page when its `sign-alive` messages stop for this long; 0 = off |
| `SIGN_PAGE_FALLBACK` | _(blank)_ | URL mode: what covers an unreachable page: blank = built-in `default.png`, `black`, or an image file name in the sign's media folder |
| `KIOSK_TRUST_SPKI` | _(blank)_ | URL mode: base64 SPKI pin(s) of a private host's certificate (re-run `pat-sig install`) |

---

## Topics

| Topic | Direction | Purpose |
|---|---|---|
| `pat-sig/{id}/data` | backend → device | Pre-download task media (no playback) |
| `pat-sig/{id}/alert` | backend → device | Play alert now (`action:"play"`) / stop (`action:"clear"`) |
| `pat-sig/{id}/status` | backend → device | Set task status (e.g. `SKIPING`, `ARCHIVED`) |
| `pat-sig/{id}/action` | device → backend | Report `downloaded` / `playing` / `requeue` / `completed` |

---

## Production vs development server

`pat-sig run` serves the app with **gunicorn** (production WSGI). It is pinned
to **a single worker** on purpose: the MQTT client and the scheduler are started
once in `home/apps.py` `ready()`, so more than one worker would spawn duplicate
MQTT clients/schedulers and double-fire alerts and history rows.

```bash
uv run pat-sig run                      # gunicorn, --workers 1 (production)
uv run pat-sig run --dev                # Django runserver (local dev only)
uv run pat-sig run --host 0.0.0.0 --port 8000
```

For horizontal scaling you would move the MQTT client + scheduler into a
separate process (a management command) rather than `apps.ready()`, then run
gunicorn with multiple workers for HTTP only.

## Development

```bash
uv sync
uv run pat-sig run --dev --host 127.0.0.1 --port 8000   # migrate + runserver
```

The Django project lives in `src/pat_sig/module/dsm/` (SQLite local state). The
MQTT client and scheduler start automatically via `home/apps.py` `ready()`.

Tests (not run by CI; CI runs `uv sync --frozen`, byte-compile, `manage.py
check` and a template render):

```bash
uv run python tests/test_mqtt_reconnect.py          # each tests/*.py runs on its own
uv run python tests/test_install_traps.py
python3 tests/test_stream_supervisor.py             # POSIX only
cd src/pat_sig/module/dsm && PAT_SIG_NO_SERVICES=1 uv run python manage.py test home
```
