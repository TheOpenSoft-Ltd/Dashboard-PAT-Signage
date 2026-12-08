# AGENTS.md

## Project
- PAT Signage (DSM) sign-board software: Django **4.2.x LTS** (locked in `uv.lock`)
  + a `pat-sig` CLI (rich-click)
- Python: `requires-python >= 3.9` (`.python-version` = 3.9; Debian 11 ships 3.9).
  `scripts/install.sh` runs it on Python >= 3.11 and provisions 3.11 when missing
- Package manager: `uv`; build backend `uv_build`
- Entry point: `pat-sig` = `pat_sig.__main__:run` (`src/pat_sig/cli/main.py`)

## Structure
- `src/pat_sig/cli/` - CLI commands (`init`, `run`, `install`, `list`, `start`/`stop`/`restart`/`status`/`logs`/`uninstall`)
- `src/pat_sig/config.py` - paths: installed project copy `~/.config/pat-sig/dsm`, service names
- `src/pat_sig/module/dsm/` - Django project (`core/` settings, `home/` app: MQTT service, scheduler, handlers, media downloads)
- `src/pat_sig/module/worker/` - `stream.sh` (screen -> RTMP, X11 + Wayland) and `stream_supervisor.py` (X11 stream with a progress watchdog)
- `scripts/install.sh` - board installer (installs `main` by default; `--ref`, `--version`)
- `scripts/mqtt-watchdog/` - MQTT reconnect-wedge watchdog (script + systemd service/timer), installed by `scripts/install.sh`
- `tests/` - behaviour tests, each a plain Python script

## Commands
- Install deps: `uv sync` (the project is installed editable into `.venv`)
- Run CLI: `uv run pat-sig ...`
- Dev server: `uv run pat-sig run --dev --host 127.0.0.1 --port 8000`

## Tests and CI
- Tests exist; run each on its own:
  - `uv run python tests/test_mqtt_reconnect.py`
  - `uv run python tests/test_report_ordering.py`
  - `uv run python tests/test_alert_channel_ping.py`
  - `uv run python tests/test_install_traps.py`
  - `python3 tests/test_stream_supervisor.py` (POSIX only)
  - `cd src/pat_sig/module/dsm && PAT_SIG_NO_SERVICES=1 uv run python manage.py test home` (`home/test_media.py`)
- CI (`.github/workflows/ci.yaml`, PRs into `develop`/`main`) runs `uv sync --frozen`,
  `compileall`, `manage.py check` and a template render. It does **not** run the tests.
