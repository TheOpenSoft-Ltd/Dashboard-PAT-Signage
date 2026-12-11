import logging
import os

from django.apps import AppConfig


class HomeConfig(AppConfig):
    default_auto_field = "django.db.models.BigAutoField"  # type: ignore
    name = "home"

    def ready(self):
        # Read-only CLI commands (e.g. `pat-sig list`) boot Django just to query
        # the ORM and set this flag so we don't spin up the MQTT client or the
        # scheduler for a one-shot read.
        if os.environ.get("PAT_SIG_NO_SERVICES") == "1":
            return

        from django.conf import settings

        # URL mode (SIGN_PAGE_URL set): the screen is a page served elsewhere
        # and no tasks arrive, so neither the MQTT client nor the scheduler
        # runs. A client with no broker would log a reconnect every few
        # seconds, and the MQTT watchdog would restart pat-sig over and over.
        if getattr(settings, "SIGN_PAGE_URL", ""):
            logging.getLogger(__name__).info(
                "URL mode: showing the sign page; MQTT and the scheduler stay off"
            )
            return

        from home.services.mqtt_service import mqtt_service  # type: ignore
        from home.services.scheduler_service import scheduler_service  # type: ignore
        from home.signals import mqtt_message_received
        from home.handlers import handle_mqtt_message

        mqtt_service.connect()
        scheduler_service.start()
        mqtt_message_received.connect(handle_mqtt_message)

        # A download cut off by a restart left a .part behind. The next re-send
        # of its task resumes it; one older than a link's life (24 h) never
        # will, so it only takes space.
        try:
            from django.conf import settings

            from home.media_download import cleanup_stale_parts

            cleanup_stale_parts(settings.MEDIA_ROOT / "signage")
        except Exception:
            pass
