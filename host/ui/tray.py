"""
Icono de bandeja del sistema de Windows (System Tray) para SecureDeck / RemoteControler Host.

Orquesta:
1. El Panel Web Local Zero-Trust en `127.0.0.1` (`LocalWebPanelServer`), siempre disponible
   aunque Tailscale esté desconectado o exista un error de arranque TLS.
2. El servidor principal `wss://` (`HostServerController`) con auto-recuperación TLS y reintento Tailscale.
3. El icono nativo en la bandeja del sistema (`pystray` + `Pillow`) con menú contextual:
   - Abrir Panel Web
   - Reintentar servidor TLS
   - Salir
   Con degradación limpia si `pystray` no está disponible o el entorno no soporta bandeja gráfica.
"""

from __future__ import annotations

import logging
import subprocess
import threading
import time
import webbrowser
from pathlib import Path
from typing import Callable, Optional

from PIL import Image, ImageDraw

from host.core.updater import build_host_restart_command
from host.engine.handlers.power import (
    register_pre_shutdown_hook,
    unregister_pre_shutdown_hook,
)
from host.ui.web_panel import (
    DEFAULT_WEB_PANEL_PORT,
    HostServerController,
    LocalWebPanelServer,
)

logger = logging.getLogger("RemoteControler.Tray")


def build_tray_icon_image(size: int = 64) -> Image.Image:
    """Genera en memoria el icono vectorial dark-tech de SecureDeck para la bandeja de Windows."""
    dim = max(16, int(size))
    img = Image.new("RGBA", (dim, dim), (0, 0, 0, 0))
    draw = ImageDraw.Draw(img)

    pad = max(2, dim // 12)
    radius = max(4, dim // 5)
    # Fondo oscuro redondeado con borde índigo
    draw.rounded_rectangle(
        [pad, pad, dim - pad, dim - pad],
        radius=radius,
        fill=(17, 20, 28, 255),
        outline=(99, 102, 241, 255),
        width=max(2, dim // 18),
    )

    # Cuadrícula minimalista de 4 teclas tipo Stream Deck
    cell = max(4, (dim - pad * 4) // 3)
    gap = max(2, dim // 14)
    total_grid = cell * 2 + gap
    start_x = (dim - total_grid) // 2
    start_y = (dim - total_grid) // 2
    cell_radius = max(2, cell // 4)

    colors = [
        (99, 102, 241, 255),   # Indigo
        (16, 185, 129, 255),   # Esmeralda (TLS OK)
        (56, 189, 248, 255),   # Cian
        (129, 140, 248, 255),  # Indigo claro
    ]
    idx = 0
    for row in range(2):
        for col in range(2):
            x0 = start_x + col * (cell + gap)
            y0 = start_y + row * (cell + gap)
            draw.rounded_rectangle(
                [x0, y0, x0 + cell, y0 + cell],
                radius=cell_radius,
                fill=colors[idx],
            )
            idx += 1

    return img


class HostTrayApplication:
    """Aplicación de bandeja del sistema que mantiene vivo el Host y abre el Panel Web Local."""

    def __init__(
        self,
        *,
        controller: Optional[HostServerController] = None,
        web_port: int = DEFAULT_WEB_PANEL_PORT,
        dev_mode: Optional[bool] = None,
        open_browser_on_start: bool = True,
        browser_opener: Callable[[str], bool] = webbrowser.open,
    ) -> None:
        self.controller = controller or HostServerController(dev_mode=dev_mode, auto_start_wss=False)
        self.panel_server = LocalWebPanelServer(self.controller, preferred_port=web_port)
        self.open_browser_on_start = bool(open_browser_on_start)
        self._browser_opener = browser_opener
        self._stop_event = threading.Event()
        self._tray_icon: object | None = None
        self._restart_requested = False
        self._repo_root = Path(__file__).resolve().parent.parent.parent
        self.controller.set_restart_handler(self.schedule_restart)
        register_pre_shutdown_hook(self.request_exit)

    @property
    def authenticated_panel_url(self) -> str:
        return self.panel_server.authenticated_url

    def open_web_panel(self, *_args) -> bool:
        """Abre el Panel Web Local en el navegador predeterminado usando el token efímero."""
        try:
            return bool(self._browser_opener(self.panel_server.authenticated_url))
        except Exception as exc:
            logger.error("No se pudo abrir el navegador predeterminado: %s", exc)
            return False

    def retry_tls_server(self, *_args) -> None:
        """Relanza el servidor TLS en un hilo auxiliar para no bloquear la bandeja del sistema."""
        def _worker() -> None:
            try:
                self.controller.retry_start()
            except Exception as exc:
                logger.error("Error reintentando el inicio del servidor TLS desde la bandeja: %s", exc)

        threading.Thread(
            target=_worker,
            name="SecureDeck-Tray-Retry",
            daemon=True,
        ).start()

    def request_exit(self, icon: object | None = None, *_args) -> None:
        """Detiene ordenadamente el icono de bandeja, el Panel Web Local y el servidor `wss://`."""
        unregister_pre_shutdown_hook(self.request_exit)
        self._stop_event.set()
        target_icon = icon or self._tray_icon
        if target_icon is not None and hasattr(target_icon, "stop"):
            try:
                target_icon.stop()
            except Exception as exc:
                logger.debug("Error no crítico deteniendo icono de bandeja: %s", exc)
        self.panel_server.stop()
        self.controller.shutdown()

    def schedule_restart(self, delay_seconds: float = 1.2) -> None:
        """
        Programa un reinicio ordenado del Host tras un breve margen para permitir
        que la respuesta HTTP del Panel Web se entregue antes de cerrar puertos.
        """
        self._restart_requested = True

        def _delayed_restart() -> None:
            time.sleep(max(0.1, float(delay_seconds)))
            self.request_exit()

        threading.Thread(
            target=_delayed_restart,
            name="SecureDeck-Clean-Restart",
            daemon=True,
        ).start()

    def _spawn_restarted_host(self) -> None:
        """Relanza el Host una única vez después de haber liberado el Panel Web, `wss://` y `pystray`."""
        if not self._restart_requested:
            return
        self._restart_requested = False
        cmd = build_host_restart_command(self._repo_root)
        try:
            subprocess.Popen(cmd, cwd=str(self._repo_root))
            logger.info("Nuevo proceso de SecureDeck Host lanzado tras cierre ordenado.")
        except Exception as exc:
            logger.error("No se pudo relanzar automáticamente SecureDeck Host: %s", exc)

    def _start_services(self) -> None:
        # 1. Arrancar primero el Panel Web Local en 127.0.0.1 para garantizar acceso siempre
        self.panel_server.start()
        # 2. Arrancar el servidor principal wss:// en segundo plano
        threading.Thread(
            target=self.controller.start_server,
            name="SecureDeck-Initial-WSS-Start",
            daemon=True,
        ).start()
        # 3. Abrir navegador autenticado si procede
        if self.open_browser_on_start:
            self.open_web_panel()

    def run(self) -> None:
        """
        Inicia el Panel Web Local + servidor `wss://` y ejecuta el bucle de System Tray.
        Si `pystray` no está instalado o no se puede inicializar, degrada limpiamente
        manteniendo el Host vivo hasta recibir interrupción (`Ctrl+C`) o `request_exit()`.
        """
        self._start_services()

        try:
            import pystray  # type: ignore[import-not-found]
        except ImportError:
            logger.warning(
                "Paquete 'pystray' no instalado; ejecutando Panel Web Local sin icono de bandeja en %s",
                self.panel_server.base_url,
            )
            self._wait_without_tray()
            return

        try:
            menu = pystray.Menu(
                pystray.MenuItem("Abrir Panel Web", self.open_web_panel, default=True),
                pystray.MenuItem("Reintentar servidor TLS", self.retry_tls_server),
                pystray.Menu.SEPARATOR,
                pystray.MenuItem("Salir", self.request_exit),
            )
            icon = pystray.Icon(
                "SecureDeckHost",
                build_tray_icon_image(64),
                "SecureDeck Host (Zero-Trust)",
                menu,
            )
            self._tray_icon = icon
            icon.run()
        except Exception as exc:
            logger.warning(
                "No se pudo inicializar el icono de bandeja del sistema (%s). Manteniendo Panel Web activo.",
                exc,
            )
            self._wait_without_tray()
        finally:
            self.panel_server.stop()
            self.controller.shutdown()
            if self._restart_requested:
                self._spawn_restarted_host()

    def _wait_without_tray(self) -> None:
        print(f"[*] SecureDeck Panel Web Local activo en: {self.panel_server.base_url}")
        print("[*] Pulsa Ctrl+C para detener el Host.")
        try:
            while not self._stop_event.wait(0.5):
                continue
        except KeyboardInterrupt:
            logger.info("Interrupción recibida; deteniendo SecureDeck Host...")
        finally:
            self.panel_server.stop()
            self.controller.shutdown()
            if self._restart_requested:
                self._spawn_restarted_host()


def launch_web_tray(
    *,
    minimized: bool = False,
    dev_mode: bool = False,
    web_port: int = DEFAULT_WEB_PANEL_PORT,
    open_browser: Optional[bool] = None,
) -> None:
    """Punto de entrada principal para ejecutar el Panel Web Local Zero-Trust + System Tray."""
    should_open = (not minimized) if open_browser is None else bool(open_browser)
    app = HostTrayApplication(
        dev_mode=dev_mode if dev_mode else None,
        web_port=web_port,
        open_browser_on_start=should_open,
    )
    app.run()
