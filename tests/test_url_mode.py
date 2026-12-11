#!/usr/bin/env python3
"""
Tests for URL mode (SIGN_PAGE_URL): the kiosk shows a page served elsewhere instead of media tasks.
Run from the repo root:

    uv run python tests/test_url_mode.py

Django part (settings configured in-process, no database touched): URL mode starts neither the MQTT
client nor the scheduler; the home page is the frame wrapper (home/page.html) with the URL passed only
through json_script, so a hostile URL cannot close the script tag; the JSON answer gives the mode, not
the URL (it may carry a token); bad SIGN_PAGE_* values fall back to safe ones.

Shell part: the kiosk launcher (install.py KIOSK_LAUNCHER) is rendered and run with a fake Chromium
that prints its arguments: the SPKI pin flags appear only for a well-formed KIOSK_TRUST_SPKI, always
together with --user-data-dir, and a CRLF .env is read correctly. Needs sh (Linux, macOS, Git Bash on
Windows; TEST_SH=/path/to/sh picks one) and is skipped without it.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import types
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
DSM = ROOT / "src" / "pat_sig" / "module" / "dsm"
sys.path.insert(0, str(ROOT / "src"))

FAILED = []
PASSED = [0]


def check(name, cond, detail=""):
    if cond:
        PASSED[0] += 1
        print("ok   " + name)
    else:
        FAILED.append(name)
        print("FAIL " + name + ("\n     " + str(detail)[:400] if detail else ""))


def settings_in_subprocess(env):
    """Import core.settings fresh with the given environment; return the SIGN_PAGE_* values."""
    code = (
        "import json, sys; sys.path.insert(0, sys.argv[1]); import core.settings as s; "
        "print(json.dumps([s.SIGN_PAGE_URL, s.SIGN_PAGE_CHECK_S, s.SIGN_PAGE_FAILS, s.SIGN_PAGE_HEARTBEAT_S,"
        " s.SIGN_PAGE_FALLBACK]))"
    )
    e = {k: v for k, v in os.environ.items() if not k.startswith("SIGN_PAGE_")}
    e.update(env)
    p = subprocess.run([sys.executable, "-c", code, str(DSM)], env=e, capture_output=True, text=True, timeout=60)
    if p.returncode != 0:
        return None, p.stderr
    return json.loads(p.stdout.strip().splitlines()[-1]), ""


def settings_tests():
    v, err = settings_in_subprocess({"SIGN_PAGE_URL": " https://sign.example/sign/PAT-D1 "})
    check("settings: https URL taken (trimmed)", v and v[0] == "https://sign.example/sign/PAT-D1", err)
    check("settings: defaults 15 s / 2 fails / no heartbeat / built-in fallback", v and v[1:] == [15, 2, 0, ""], v)
    for bad in ("javascript:alert(1)", "ftp://sign.example/x", "file:///etc/passwd", "sign.example/x"):
        v, err = settings_in_subprocess({"SIGN_PAGE_URL": bad})
        check("settings: %r refused (media mode)" % bad, v and v[0] == "", (v, err))
    v, err = settings_in_subprocess({"SIGN_PAGE_CHECK_S": "abc", "SIGN_PAGE_FAILS": "0", "SIGN_PAGE_HEARTBEAT_S": "-5"})
    check("settings: unreadable / too small values fall back or clamp", v and v[1:4] == [15, 1, 0], (v, err))
    v, err = settings_in_subprocess({"SIGN_PAGE_CHECK_S": "1", "SIGN_PAGE_FAILS": "99", "SIGN_PAGE_HEARTBEAT_S": "99999"})
    check("settings: out-of-range values clamp (5 s .. / ..20 / ..3600 s)", v and v[1:4] == [5, 20, 3600], (v, err))
    for good in ("black", "plant-standby.png", "Sign_1.JPG", "x.webp"):
        v, err = settings_in_subprocess({"SIGN_PAGE_FALLBACK": good})
        check("settings: fallback %r taken" % good, v and v[4] == good, (v, err))
    for bad in ("../x.png", "/etc/x.png", "x.svg", "a b.png", ".hidden.png", "x.png\"><script>"):
        v, err = settings_in_subprocess({"SIGN_PAGE_FALLBACK": bad})
        check("settings: fallback %r refused (built-in picture)" % bad, v and v[4] == "", (v, err))


def django_tests():
    os.environ["SIGN_PAGE_URL"] = "https://sign.example/sign/PAT-D1?t=abc"
    os.environ.pop("PAT_SIG_NO_SERVICES", None)
    os.environ.setdefault("DJANGO_SETTINGS_MODULE", "core.settings")
    sys.path.insert(0, str(DSM))
    import django

    django.setup()  # runs HomeConfig.ready(): URL mode must return before MQTT / the scheduler
    check(
        "ready(): URL mode imports no MQTT client and no scheduler",
        "home.services.mqtt_service" not in sys.modules and "home.services.scheduler_service" not in sys.modules,
        [m for m in sys.modules if m.startswith("home.services")],
    )

    from django.conf import settings
    from django.test import RequestFactory
    from home import views

    rf = RequestFactory()
    r = views.home(rf.get("/"))
    body = r.content.decode()
    check("view: URL mode answers 200 with the frame wrapper", r.status_code == 200 and '<iframe id="page"' in body, body[:300])
    check("view: the URL reaches the script through json_script",
          'id="sign-page-url"' in body and json.dumps(settings.SIGN_PAGE_URL) in body, body[-1500:])
    check("view: the local default picture is the fallback", "default.png" in body)
    check("view: check / fails / heartbeat values in the script",
          "const CHECK_MS = 15000;" in body and "const FAILS = 2;" in body and "const BEAT_MS = 0;" in body)
    check("view: the frame has no src until a check passed", 'src="https://' not in body)
    check("view: with a heartbeat a loaded frame waits for sign-alive (an error page or refused frame also loads)",
          "BEAT_MS === 0 || beatSeen" in body and 'phase === "loaded" && fails === 0) reveal()' in body)

    r = views.home(rf.get("/", HTTP_ACCEPT="application/json"))
    data = json.loads(r.content.decode())
    check("view: JSON answer gives the mode, not the URL", data == {"mode": "page"} and "t=abc" not in r.content.decode(), data)

    def fallback_html(body):
        return body.split('<div id="fallback">', 1)[1].split("</div>", 1)[0]

    check("view: default fallback = the built-in picture", "default.png" in fallback_html(body), fallback_html(body))
    settings.SIGN_PAGE_FALLBACK = "black"
    fb = fallback_html(views.home(rf.get("/")).content.decode())
    check("view: fallback black = no picture", "<img" not in fb, fb)
    settings.SIGN_PAGE_FALLBACK = "plant-standby.png"
    fb = fallback_html(views.home(rf.get("/")).content.decode())
    check("view: fallback file = that file from the media folder",
          'src="%splant-standby.png"' % settings.MEDIA_URL in fb and "default.png" not in fb, fb)
    settings.SIGN_PAGE_FALLBACK = ""

    hostile = 'https://x.example/"</script><script>alert(1)</script>'
    settings.SIGN_PAGE_URL = hostile
    body = views.home(rf.get("/")).content.decode()
    check("view: a hostile URL cannot close the script tag",
          "<script>alert(1)" not in body and "\\u003C/script\\u003E" in body, body[-800:])


def find_sh():
    for cand in (os.environ.get("TEST_SH"), shutil.which("sh"), shutil.which("bash")):
        if not cand:
            continue
        try:
            if subprocess.run([cand, "-c", "echo ok"], capture_output=True, text=True, timeout=20).stdout.strip() == "ok":
                return cand
        except (OSError, subprocess.TimeoutExpired):
            pass
    return None


def sh_path(p):
    """A path as sh sees it: /c/... under Git Bash on Windows."""
    p = str(p)
    if os.name == "nt" and len(p) > 1 and p[1] == ":":
        return "/" + p[0].lower() + p[2:].replace("\\", "/")
    return p


def launcher_tests(sh):
    if "pwd" not in sys.modules:
        try:
            import pwd  # noqa: F401
        except ImportError:
            sys.modules["pwd"] = types.ModuleType("pwd")  # install.py imports it; unused here
    from pat_sig.cli.commands import install as inst

    tmp = Path(tempfile.mkdtemp())
    try:
        fake = tmp / "fake-chromium"
        fake.write_bytes(b'#!/bin/sh\nfor a in "$@"; do echo "ARG $a"; done\n')  # LF on every OS
        fake.chmod(0o755)
        env_file = tmp / "dot.env"
        launcher = tmp / "kiosk.sh"
        launcher.write_bytes(
            inst.KIOSK_LAUNCHER.format(
                chrome=sh_path(fake), chrome_flags=inst.CHROME_FLAGS, url="http://localhost:8000/", env_path=sh_path(env_file)
            ).encode()
        )

        def run(env_text):
            env_file.write_bytes(env_text.encode())
            e = {k: v for k, v in os.environ.items() if k not in ("WAYLAND_DISPLAY", "DISPLAY")}
            e["XDG_RUNTIME_DIR"] = sh_path(tmp)
            p = subprocess.run([sh, sh_path(launcher)], env=e, capture_output=True, text=True, timeout=60)
            args = [l[4:] for l in p.stdout.splitlines() if l.startswith("ARG ")]
            return args, p.stderr

        pinflag = "--ignore-certificate-errors-spki-list="
        args, err = run("DEVICE_ID=PAT-D1\nSIGN_PAGE_URL=https://sign.example/\n")
        check("launcher: no pin = no pin flags, no profile dir",
              "--kiosk" in args and args[-1] == "http://localhost:8000/"
              and not any(a.startswith((pinflag, "--user-data-dir")) for a in args), (args, err))
        args, err = run("KIOSK_TRUST_SPKI=AbC+/=,dEf=\n")
        check("launcher: a good pin adds the pin list + a tmpfs profile",
              pinflag + "AbC+/=,dEf=" in args and "--user-data-dir=" + sh_path(tmp) + "/pat-sig-kiosk-profile" in args,
              (args, err))
        args, err = run("KIOSK_TRUST_SPKI=AbC=\r\n")
        check("launcher: a CRLF .env is read without the CR", pinflag + "AbC=" in args, (args, err))
        args, err = run("KIOSK_TRUST_SPKI=a;touch /tmp/x $(id)\n")
        check("launcher: odd characters ignored, with a message",
              not any(a.startswith((pinflag, "--user-data-dir")) for a in args) and "odd characters" in err, (args, err))
        args, err = run("KIOSK_TRUST_SPKI=old=\nKIOSK_TRUST_SPKI=new=\n")
        check("launcher: the last KIOSK_TRUST_SPKI line wins", pinflag + "new=" in args, (args, err))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def main():
    settings_tests()
    sh = find_sh()
    if sh:
        launcher_tests(sh)
    else:
        print("skip launcher tests: no sh found (set TEST_SH)")
    django_tests()  # last: django.setup() fixes this process's settings
    print("== %d passed, %d failed" % (PASSED[0], len(FAILED)))
    return 1 if FAILED else 0


if __name__ == "__main__":
    sys.exit(main())
