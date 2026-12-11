#!/usr/bin/env python3
"""
Tests for the sign-board install path. Run from the repo root:

    uv run python tests/test_install_traps.py

Python part: `pat-sig init` / `pat-sig install` refuse to work inside the pipx package when the
project copy is missing, DEVICE_ID validation, the .env that init writes, and the stream unit's
ExecStart choice (supervisor on X11, stream.sh on Wayland).

Shell part: scripts/install.sh is sourced in bash (its main() does not run when sourced) with stubs
for apt-cache and loginctl. Nothing is installed or downloaded. Covers: prompts read from the
terminal and not stdin (the `curl | bash` case), unattended values from PAT_SIG_* variables, a blank
or wildcard DEVICE_ID refused, the TLS / RTMP keys written, source selection (main by default,
--ref, --version), apt package alternatives, board / desktop-session notes. Needs bash (Linux,
macOS, Git Bash on Windows; TEST_BASH=/path/to/bash picks one) and is skipped without it.
"""
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import types
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
INSTALL_SH = ROOT / "scripts" / "install.sh"
sys.path.insert(0, str(ROOT / "src"))

FAILED = []


def check(name, cond, detail=""):
    if cond:
        print("ok   " + name)
    else:
        print("FAIL " + name + (": " + detail if detail else ""))
        FAILED.append(name)


# --------------------------------------------------------------------------- python: init / install
def python_tests():
    from click.testing import CliRunner

    import pat_sig.config as config
    from pat_sig.cli.commands import init as init_mod

    tmp = Path(tempfile.mkdtemp())
    fake_pkg = tmp / "venv" / "lib" / "python3.11" / "site-packages" / "pat_sig"
    (fake_pkg / "module" / "dsm").mkdir(parents=True)
    copy_dir = tmp / "home" / ".config" / "pat-sig" / "dsm"

    orig = (config.get_package_dir, config.INSTALLED_PROJECT_DIR)
    config.get_package_dir = lambda: fake_pkg
    config.INSTALLED_PROJECT_DIR = copy_dir
    runner = CliRunner()
    try:
        check("installed package detected", config.is_installed_package())
        check("missing project copy detected", config.project_copy_missing())

        r = runner.invoke(init_mod.init, [], input="PAT-DTEST\n")
        check("init without the project copy fails", r.exit_code == 1, repr(r.output))
        check("... and says why", "No project copy" in r.output, repr(r.output))
        check(
            "... and writes nothing into the package",
            not (fake_pkg / "module" / "dsm" / ".env").exists(),
        )

        copy_dir.mkdir(parents=True)
        (copy_dir / "manage.py").write_text("")
        check("project copy present -> not missing", not config.project_copy_missing())

        answers = "\n".join(
            [
                "",  # blank DEVICE_ID: asked again
                "a+b",  # wildcard: refused, asked again
                "PAT-DTEST",
                "uuid-1",
                "",  # sign page URL: blank = media mode, MQTT asked
                "broker.example",
                "y",  # TLS
                "",  # port: default 8883 with TLS
                "/certs/ca.crt",
                "/certs/client.crt",
                "/certs/client.key",
                "rtmp://ingest.example/live/key",
            ]
        ) + "\n"
        r = runner.invoke(init_mod.init, [], input=answers)
        env_path = copy_dir / ".env"
        check("init with the copy succeeds", r.exit_code == 0, repr(r.output))
        check("blank / wildcard DEVICE_ID refused", "must not be blank" in r.output, repr(r.output))
        env = env_path.read_text() if env_path.exists() else ""
        for line in (
            "DEVICE_ID=PAT-DTEST",
            "DSM_ID=uuid-1",
            "MQTT_BROKER=broker.example",
            "MQTT_PORT=8883",
            "MQTT_TLS_ENABLED=true",
            "MQTT_TLS_CA_CERTS=/certs/ca.crt",
            "MQTT_TLS_CERTFILE=/certs/client.crt",
            "MQTT_TLS_KEYFILE=/certs/client.key",
            "RTMP_URL=rtmp://ingest.example/live/key",
        ):
            check("init .env has " + line.split("=")[0], line in env.splitlines(), env)

        # URL mode: no MQTT prompts, the URL + pin written, MQTT left harmless
        before = env_path.read_text()
        r = runner.invoke(
            init_mod.init,
            ["--device-id", "PAT-DURL", "--dsm-id", "u"],
            input="y\nhttps://sign.example/sign/PAT-DURL?t=abc\nAbC+/=,dEf=\n\n",
        )
        env = env_path.read_text() if env_path.exists() else ""
        check("init URL mode succeeds", r.exit_code == 0, repr(r.output))
        check("init URL mode asks no MQTT", "MQTT Broker" not in r.output, repr(r.output))
        for line in (
            "SIGN_PAGE_URL=https://sign.example/sign/PAT-DURL?t=abc",
            "KIOSK_TRUST_SPKI=AbC+/=,dEf=",
            "MQTT_BROKER=",
            "MQTT_PORT=1883",
            "MQTT_TLS_ENABLED=false",
            "RTMP_URL=",
        ):
            check("init URL mode .env has " + line, line in env.splitlines(), env)
        for bad_url in ("ftp://sign.example/x", "https://sign.example/a b", "javascript:alert(1)"):
            r = runner.invoke(init_mod.init, ["--device-id", "PAT-DURL", "--dsm-id", "u"], input="y\n%s\n" % bad_url)
            check("init refuses sign page URL %r" % bad_url, r.exit_code == 1 and "http://" in r.output, repr(r.output))
        r = runner.invoke(
            init_mod.init, ["--device-id", "PAT-DURL", "--dsm-id", "u"], input="y\nhttps://sign.example/x\nabc;rm -rf /\n"
        )
        check("init refuses an SPKI pin with odd characters", r.exit_code == 1 and "base64" in r.output, repr(r.output))
        env_path.write_text(before)

        r = runner.invoke(init_mod.init, ["--device-id", ""])
        check("init --device-id '' is a usage error", r.exit_code == 2, repr(r.output))

        before = env_path.read_text()
        r = runner.invoke(init_mod.init, ["--device-id", "PAT-DNEW"], input="n\n")
        check("init keeps an existing .env when not confirmed", r.exit_code == 1 and env_path.read_text() == before)

        r = runner.invoke(
            init_mod.init,
            ["--device-id", "PAT-DNEW", "--dsm-id", "u"],
            input="y\n\nb\ny\n\n\n/certs/client.crt\n\n\n",
        )
        check("init refuses a client cert without a key", r.exit_code == 1 and "go together" in r.output, repr(r.output))

        config.get_package_dir = lambda: ROOT / "src" / "pat_sig"
        check("source checkout is not an installed package", not config.is_installed_package())
    finally:
        config.get_package_dir, config.INSTALLED_PROJECT_DIR = orig
        shutil.rmtree(tmp, ignore_errors=True)

    # install.py imports pwd (POSIX); a stub is enough for the pure helpers tested here.
    try:
        import pwd  # noqa: F401
    except ImportError:
        sys.modules["pwd"] = types.ModuleType("pwd")
    from pat_sig.cli.commands import install as inst

    exec_start, extra, _ = inst._stream_exec("x11", True, True)
    check(
        "X11: stream unit runs the supervisor",
        exec_start == "/usr/bin/python3 -u " + config.STREAM_SUPERVISOR_PATH and "KillMode=mixed" in extra,
        exec_start,
    )
    check("Wayland: stream.sh", inst._stream_exec("wayland", True, True)[0] == config.STREAM_SCRIPT_PATH)
    check("no system python3: stream.sh", inst._stream_exec("x11", True, False)[0] == config.STREAM_SCRIPT_PATH)
    check("--no-stream-supervisor: stream.sh", inst._stream_exec("x11", False, True)[0] == config.STREAM_SCRIPT_PATH)

    unit = inst.STREAM_TEMPLATE.format(
        kiosk="k", user="u", uid=1000, display_env="", stream_env="Environment=RTMP_URL=x\n",
        exec_start="/usr/local/bin/pat-sig-stream.sh", service_extra="",
    )
    check("stream unit without extras has no blank line in [Service]", "\n\nRestart=" not in unit, unit)
    sup = (ROOT / "src" / "pat_sig" / "module" / "worker" / "stream_supervisor.py").read_text()
    check(
        "supervisor's Wayland hand-over path is where install puts stream.sh",
        '"%s"' % config.STREAM_SCRIPT_PATH in sup,
    )
    check("CM5 is Pi 5 class", inst._is_pi5_class("Raspberry Pi Compute Module 5 Rev 1.0"))
    check("CM4 is not Pi 5 class", not inst._is_pi5_class("Raspberry Pi Compute Module 4 Rev 1.1"))


# --------------------------------------------------------------------------- shell: install.sh
def find_bash():
    for cand in (os.environ.get("TEST_BASH"), shutil.which("bash")):
        if not cand:
            continue
        try:
            out = subprocess.run([cand, "-c", "echo ok"], capture_output=True, text=True, timeout=20)
        except (OSError, subprocess.TimeoutExpired):
            continue
        if out.returncode == 0 and out.stdout.strip() == "ok":
            return cand
    return None


def bash_path(p):
    """A path as bash sees it: /c/... under Git Bash on Windows (the installer expects POSIX
    absolute paths), unchanged elsewhere."""
    s = Path(p).as_posix()
    if os.name == "nt" and len(s) > 1 and s[1] == ":":
        s = "/" + s[0].lower() + s[2:]
    return s


def shell_tests(bash):
    tmp = Path(tempfile.mkdtemp())
    home = tmp / "home"
    home.mkdir()
    os_release = tmp / "os-release"
    os_release.write_text('ID=debian\nVERSION_ID="12"\n')
    script = bash_path(INSTALL_SH)

    def run(body, env=None, stdin_text=None):
        e = {k: v for k, v in os.environ.items() if not k.startswith(("PAT_SIG_", "INSTALL_"))}
        e.update(
            HOME=bash_path(home),
            OS_RELEASE_FILE=bash_path(os_release),
            DEVICE_TREE_MODEL_FILE=bash_path(tmp / "no-model"),
            LIGHTDM_CONF=bash_path(tmp / "no-lightdm.conf"),
            PAT_SIG_RUNTIME_ROOT=bash_path(tmp / "no-run-user"),
            PAT_SIG_NON_INTERACTIVE="1",
        )
        e.update(env or {})
        # $0 must differ from the sourced path, or install.sh's main() would run.
        p = subprocess.run(
            [bash, "-c", 'source "$1"; ' + body, "install-sh-test", script],
            env=e,
            input=stdin_text if stdin_text is not None else "",
            capture_output=True,
            text=True,
            timeout=60,
        )
        return p.returncode, p.stdout, p.stderr

    env_file = home / ".config" / "pat-sig" / "dsm" / ".env"

    def reset():
        if env_file.exists():
            env_file.unlink()

    certs = home / "certs"
    certs.mkdir()
    for n in ("ca.crt", "client.crt", "client.key"):
        (certs / n).write_text("x")

    full = {
        "PAT_SIG_DEVICE_ID": "PAT-DTEST",
        "PAT_SIG_DSM_ID": "uuid-1",
        "PAT_SIG_MQTT_BROKER": "broker.example",
        "PAT_SIG_MQTT_TLS_ENABLED": "true",
        "PAT_SIG_MQTT_TLS_CA_CERTS": "~/certs/ca.crt",
        "PAT_SIG_MQTT_TLS_CERTFILE": bash_path(certs / "client.crt"),
        "PAT_SIG_MQTT_TLS_KEYFILE": bash_path(certs / "client.key"),
        "PAT_SIG_RTMP_URL": "rtmp://ingest.example/live/key",
    }

    # unattended, every value from the environment
    reset()
    rc, out, err = run("collect_env; write_env", full)
    env = env_file.read_text() if env_file.exists() else ""
    check("sh: unattended install writes the .env", rc == 0 and env, err)
    want = {
        "DEVICE_ID": "PAT-DTEST",
        "DSM_ID": "uuid-1",
        "MQTT_BROKER": "broker.example",
        "MQTT_PORT": "8883",
        "MQTT_TLS_ENABLED": "true",
        "MQTT_TLS_CA_CERTS": bash_path(home / "certs" / "ca.crt"),
        "MQTT_TLS_CERTFILE": bash_path(certs / "client.crt"),
        "MQTT_TLS_KEYFILE": bash_path(certs / "client.key"),
        "RTMP_URL": "rtmp://ingest.example/live/key",
    }
    for k, v in want.items():
        check("sh: .env %s" % k, "%s=%s" % (k, v) in env.splitlines(), env)
    if os.name == "posix" and env_file.exists():
        check("sh: .env is private (600)", stat.S_IMODE(env_file.stat().st_mode) == 0o600)

    # URL mode: the page + pin written, MQTT values ignored even when given, no MQTT prompt
    reset()
    url = "https://sign.example/sign/PAT-DTEST?t=abc"
    rc, out, err = run(
        "collect_env; write_env",
        dict(full, PAT_SIG_SIGN_PAGE_URL=url, PAT_SIG_KIOSK_TRUST_SPKI="AbC+/=,dEf="),
    )
    env = env_file.read_text() if env_file.exists() else ""
    check("sh: URL mode writes the .env", rc == 0 and env, err)
    for line in ("SIGN_PAGE_URL=" + url, "KIOSK_TRUST_SPKI=AbC+/=,dEf=", "MQTT_BROKER=", "MQTT_PORT=1883",
                 "MQTT_TLS_ENABLED=false", "MQTT_TLS_CERTFILE=", "RTMP_URL=rtmp://ingest.example/live/key"):
        check("sh: URL mode .env %s" % line, line in env.splitlines(), env)
    check("sh: URL mode says no MQTT is needed", "no MQTT settings are needed" in err + out, err)
    for bad in ("ftp://sign.example/x", "https://sign.example/a b", "javascript:alert(1)"):
        reset()
        rc, out, err = run("collect_env", dict(full, PAT_SIG_SIGN_PAGE_URL=bad))
        check("sh: sign page URL %r refused" % bad, rc != 0 and "http://" in err, err)
    reset()
    rc, out, err = run("collect_env", dict(full, PAT_SIG_SIGN_PAGE_URL=url, PAT_SIG_KIOSK_TRUST_SPKI="a;b"))
    check("sh: SPKI pin with odd characters refused", rc != 0 and "base64" in err, err)
    reset()
    answers_url = tmp / "answers-url"
    answers_url.write_text("PAT-DX\nuuid\n%s\n\n\n" % url)
    rc, out, err = run("collect_env; write_env", {"PAT_SIG_NON_INTERACTIVE": "0", "PAT_SIG_TTY": bash_path(answers_url)})
    env = env_file.read_text() if env_file.exists() else ""
    check("sh: interactive URL mode asks no MQTT", rc == 0 and "SIGN_PAGE_URL=" + url in env.splitlines()
          and "MQTT broker" not in err, err)
    reset()

    # blank / wildcard / missing DEVICE_ID
    for label, value in (("blank", ""), ("spaces", "   "), ("wildcard", "PAT-+"), ("slash", "a/b")):
        reset()
        rc, out, err = run("collect_env; write_env", dict(full, PAT_SIG_DEVICE_ID=value))
        check("sh: %s DEVICE_ID refused" % label, rc != 0 and "DEVICE_ID" in err and not env_file.exists(), err)
    reset()
    e = dict(full)
    del e["PAT_SIG_DEVICE_ID"]
    rc, out, err = run("collect_env", e)
    check("sh: no terminal and no PAT_SIG_DEVICE_ID -> clear error", rc != 0 and "No terminal" in err, err)

    # interactive: answers come from the terminal (PAT_SIG_TTY), never from stdin
    reset()
    answers = tmp / "answers"
    answers.write_text("\nPAT-DX\nuuid\n\n\nn\n\n\n")
    rc, out, err = run(
        "collect_env; write_env",
        {"PAT_SIG_NON_INTERACTIVE": "0", "PAT_SIG_TTY": bash_path(answers)},
        stdin_text="this is the piped script, not an answer\n",
    )
    env = env_file.read_text() if env_file.exists() else ""
    check("sh: prompts read the terminal, not stdin (curl | bash)", rc == 0 and "DEVICE_ID=PAT-DX" in env.splitlines(), err)
    check("sh: blank DEVICE_ID at the prompt is asked again", "must not be blank" in err, err)
    for line in ("MQTT_BROKER=localhost", "MQTT_PORT=1883", "MQTT_TLS_ENABLED=false", "MQTT_TLS_CERTFILE=", "RTMP_URL="):
        check("sh: interactive defaults %s" % line, line in env.splitlines(), env)
    reset()
    answers.write_text("PAT-DX\n")
    rc, out, err = run("collect_env", {"PAT_SIG_NON_INTERACTIVE": "0", "PAT_SIG_TTY": bash_path(answers)})
    check("sh: answers running out is an error, not a hang", rc != 0 and "end of input" in err, err)

    # existing .env
    env_file.parent.mkdir(parents=True, exist_ok=True)
    env_file.write_text("DEVICE_ID=\nMQTT_BROKER=x\n")
    rc, out, err = run("collect_env")
    check("sh: existing .env with a blank DEVICE_ID stops the install", rc != 0 and "blank or invalid DEVICE_ID" in err, err)
    env_file.write_text('DEVICE_ID="PAT-DOLD"\n')
    rc, out, err = run('collect_env; write_env; echo "keep=$KEEP_ENV"')
    check("sh: existing valid .env is kept", rc == 0 and "keep=true" in out and env_file.read_text() == 'DEVICE_ID="PAT-DOLD"\n', err)

    # TLS pair / RTMP scheme
    reset()
    rc, out, err = run("collect_env", dict(full, PAT_SIG_MQTT_TLS_KEYFILE=""))
    check("sh: client cert without key refused", rc != 0 and "go together" in err, err)
    rc, out, err = run("collect_env", dict(full, PAT_SIG_MQTT_TLS_CA_CERTS="certs/ca.crt"))
    check("sh: relative certificate path refused", rc != 0 and "absolute path" in err, err)
    rc, out, err = run("collect_env", dict(full, PAT_SIG_MQTT_TLS_CERTFILE="/nonexistent/c.crt", PAT_SIG_MQTT_TLS_KEYFILE="/nonexistent/c.key"))
    check("sh: missing certificate file is a warning", rc == 0 and "does not exist yet" in err, err)
    rc, out, err = run("collect_env", dict(full, PAT_SIG_RTMP_URL="http://x/y"))
    check("sh: non-RTMP stream URL refused", rc != 0 and "rtmp://" in err, err)

    # source selection
    rc, out, err = run('parse_args; resolve_source; echo "$SOURCE_URL|$SOURCE_DESC"')
    check("sh: default source is main", rc == 0 and out.strip().endswith("/tar.gz/main|git ref main"), out + err)
    rc, out, err = run('parse_args --ref feat/x; resolve_source; echo "$SOURCE_URL"')
    check("sh: --ref picks that ref", rc == 0 and out.strip().endswith("/tar.gz/feat/x"), out + err)
    rc, out, err = run('parse_args --version v0.1.0; resolve_source; echo "$SOURCE_URL"')
    check("sh: --version pins a release asset", rc == 0 and out.strip().endswith("/releases/download/v0.1.0/pat_sig-0.1.0.tar.gz"), out + err)
    rc, out, err = run("parse_args --ref main --version v0.1.0")
    check("sh: --ref with --version refused", rc != 0, err)
    rc, out, err = run("parse_args --ref ../x")
    check("sh: odd ref refused", rc != 0, err)

    # apt alternatives
    stub = (
        "apt-cache() { case \"$2\" in git|chromium) echo '  Candidate: 1.0';; "
        "chromium-browser) echo '  Candidate: (none)';; esac; }; "
    )
    rc, out, err = run(stub + 'apt_pick git "chromium-browser|chromium" wf-recorder; echo "${APT_PICKED[*]}"')
    check("sh: apt picks chromium when chromium-browser is missing", rc == 0 and out.strip() == "git chromium", out + err)
    check("sh: a missing apt package is skipped with a warning", "wf-recorder" in err and "skipped" in err, err)
    stub2 = "apt-cache() { echo '  Candidate: 1.0'; }; "
    rc, out, err = run(stub2 + 'apt_pick "chromium-browser|chromium"; echo "${APT_PICKED[*]}"')
    check("sh: apt prefers chromium-browser when it exists", rc == 0 and out.strip() == "chromium-browser", out + err)

    # board / session notes
    model = tmp / "model"
    model.write_bytes(b"Raspberry Pi Compute Module 5 Rev 1.0\0")
    no_login = "loginctl() { :; }; "
    rc, out, err = run(no_login + 'detect_board; detect_session; echo "pi5=$PI5_CLASS session=$SESSION_TYPE"; print_platform_notes',
                       {"DEVICE_TREE_MODEL_FILE": bash_path(model)})
    check("sh: CM5 detected", "pi5=true session=unknown" in out, out + err)
    check("sh: CM5 note: no hardware H.264", "no hardware H.264" in out, out)
    check("sh: CM5 with no session yet: Wayland notes", "X11-only" in out, out)

    wl = "loginctl() { if [ \"$1\" = list-sessions ]; then echo '3 1000 pi seat0'; else echo wayland; fi; }; "
    rc, out, err = run(wl + 'detect_session; echo "session=$SESSION_TYPE"; print_platform_notes')
    check("sh: Wayland session detected via loginctl", "session=wayland" in out and "X11-only" in out, out + err)

    lightdm = tmp / "lightdm.conf"
    lightdm.write_text("[Seat:*]\nautologin-session=LXDE-pi-labwc\n")
    rc, out, err = run(no_login + 'detect_session; echo "session=$SESSION_TYPE"', {"LIGHTDM_CONF": bash_path(lightdm)})
    check("sh: Wayland from the display manager setting", "session=wayland" in out, out + err)
    lightdm.write_text("[Seat:*]\nuser-session=LXDE-pi-x\n")
    rc, out, err = run(no_login + 'detect_session; echo "session=$SESSION_TYPE"', {"LIGHTDM_CONF": bash_path(lightdm)})
    check("sh: X11 from the display manager setting", "session=x11" in out, out + err)

    model.write_bytes(b"Raspberry Pi Compute Module 4 Rev 1.1\0")
    x11 = "loginctl() { if [ \"$1\" = list-sessions ]; then echo '3 1000 pi seat0'; else echo x11; fi; }; "
    rc, out, err = run(x11 + "detect_board; detect_session; print_platform_notes; echo end",
                       {"DEVICE_TREE_MODEL_FILE": bash_path(model)})
    check("sh: CM4 on X11 prints no platform notes", rc == 0 and out.strip() == "end", out + err)

    shutil.rmtree(tmp, ignore_errors=True)


def main():
    python_tests()
    bash = find_bash()
    if bash:
        shell_tests(bash)
    else:
        print("skip shell tests: no working bash (set TEST_BASH)")
    if FAILED:
        print("\n%d failed" % len(FAILED))
        return 1
    print("\nall passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
