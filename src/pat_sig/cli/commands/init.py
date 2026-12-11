import os
import re

import rich_click as click
from rich.console import Console
from rich.panel import Panel

from pat_sig.config import (
    get_env_path,
    get_project_dir,
    project_copy_missing,
    project_copy_missing_message,
)

console = Console()


class DeviceIdType(click.ParamType):
    """A sign's DEVICE_ID: the MQTT topic prefix pat-sig/{DEVICE_ID}/...

    A blank id makes the sign subscribe to pat-sig/+/... (every sign's data,
    status and alert topics), so it is refused, as are MQTT wildcards and
    separators.
    """

    name = "device_id"

    def convert(self, value, param, ctx):
        value = (value or "").strip()
        if not value or any(c.isspace() or c in "/+#" for c in value):
            self.fail(
                "must not be blank or contain spaces, '/', '+' or '#' "
                "(a blank id subscribes this sign to every sign's topics)",
                param,
                ctx,
            )
        return value


DEVICE_ID = DeviceIdType()


@click.command()
@click.option(
    "--device-id", type=DEVICE_ID, help="Device identifier (e.g. PAT-DXXXXX)"
)
@click.option("--dsm-id", help="DSM (signage) UUID")
def init(device_id, dsm_id):
    """Initialize PAT Signage configuration (.env)."""
    # Checked before any prompt: on an installed package with no project copy,
    # the .env would land inside the pipx package.
    if project_copy_missing():
        raise click.ClickException(project_copy_missing_message())

    get_project_dir().mkdir(parents=True, exist_ok=True)
    env_path = get_env_path()

    console.print(
        Panel.fit(
            "[bold cyan]PAT Signage Initialization[/bold cyan]",
            border_style="cyan",
        )
    )

    if env_path.exists():
        click.confirm(
            f"{env_path} already exists. Overwrite it?", default=False, abort=True
        )

    if device_id is None:
        device_id = click.prompt("Device ID", type=DEVICE_ID)
    if dsm_id is None:
        dsm_id = click.prompt("DSM ID").strip()

    # URL mode: the kiosk shows this page instead of media tasks, and the sign
    # runs no MQTT client (core/settings.py), so no MQTT settings are asked.
    sign_page_url = click.prompt(
        "Sign page URL for URL mode (optional, blank = media tasks over MQTT)",
        default="",
        show_default=False,
    ).strip()
    trust_spki = ""
    if sign_page_url:
        if not re.match(r"^https?://\S+$", sign_page_url):
            raise click.ClickException(
                "The sign page URL must start with http:// or https:// and have no spaces."
            )
        trust_spki = click.prompt(
            "Certificate SPKI pin(s) of that host (base64, comma-separated; optional)",
            default="",
            show_default=False,
        ).strip()
        if not re.match(r"^[A-Za-z0-9+/=,]*$", trust_spki):
            raise click.ClickException(
                "SPKI pins are base64 values separated by commas."
            )

    mqtt_broker, mqtt_tls, mqtt_port = "", False, 1883
    if not sign_page_url:
        mqtt_broker = click.prompt("MQTT Broker Host", default="localhost")
        mqtt_tls = click.confirm("Enable MQTT TLS?", default=False)
        mqtt_port = click.prompt(
            "MQTT Broker Port", default=8883 if mqtt_tls else 1883, type=int
        )

    # TLS material (device file paths). Only asked when TLS is enabled; blank
    # CA => system trust store, blank cert/key => no client (mutual-TLS) auth.
    mqtt_ca_certs = mqtt_certfile = mqtt_keyfile = ""
    if mqtt_tls:
        mqtt_ca_certs = click.prompt(
            "MQTT TLS CA cert path (optional)", default="", show_default=False
        ).strip()
        mqtt_certfile = click.prompt(
            "MQTT TLS client cert path (optional)", default="", show_default=False
        ).strip()
        mqtt_keyfile = click.prompt(
            "MQTT TLS client key path (optional)", default="", show_default=False
        ).strip()
        if bool(mqtt_certfile) != bool(mqtt_keyfile):
            raise click.ClickException(
                "The client certificate and key go together: give both or neither."
            )

    # Optional: RTMP target for screen streaming (pat-sig-stream service). Left
    # blank => the stream service is skipped at install time.
    rtmp_url = click.prompt(
        "RTMP stream URL (optional, blank to disable)",
        default="",
        show_default=False,
    ).strip()

    lines = [
        f"DEVICE_ID={device_id}",
        f"DSM_ID={dsm_id}",
        f"MQTT_BROKER={mqtt_broker}",
        f"MQTT_PORT={mqtt_port}",
        f"MQTT_TLS_ENABLED={'true' if mqtt_tls else 'false'}",
        f"MQTT_TLS_CA_CERTS={mqtt_ca_certs}",
        f"MQTT_TLS_CERTFILE={mqtt_certfile}",
        f"MQTT_TLS_KEYFILE={mqtt_keyfile}",
        f"RTMP_URL={rtmp_url}",
        f"SIGN_PAGE_URL={sign_page_url}",
        f"KIOSK_TRUST_SPKI={trust_spki}",
    ]
    env_path.write_text("\n".join(lines) + "\n")
    # The RTMP URL can carry a stream key: keep the file private to its owner.
    try:
        os.chmod(env_path, 0o600)
    except OSError:
        pass
    console.print(f"[green]✓[/green] Config written to {env_path}")
    console.print("Next: [cyan]pat-sig install[/cyan] then [cyan]pat-sig start[/cyan]")
