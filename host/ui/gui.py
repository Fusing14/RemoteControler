"""
Panel de control de escritorio gráfico (GUI) para RemoteControler Host.
Construido con Tkinter nativo y Pillow, estilizado en modo oscuro.
Permite gestionar la sesión, vincular dispositivos móviles mediante QR,
configurar el PIN de desbloqueo, y activar el auto-arranque con Windows.
"""

import logging
import subprocess
import sys
import threading
import time
import tkinter as tk
from tkinter import ttk, messagebox
from typing import Optional, Tuple

from PIL import ImageTk
import qrcode
import uvicorn

from host.core.storage.device_store import TrustedDeviceStore
from host.core.storage.pairing import PairingManager
from host.core.storage.host_config import HostConfig
from host.core.security.anti_replay import AntiReplayValidator
from host.core.security.rate_limiter import RateLimiter
from host.core.security.tls_pinning import cleanup_uvicorn_ssl_key, collect_host_san_ips
from host.core.audit.logger import AuditLogger
from host.engine.dispatcher import CommandDispatcher
from host.engine.handlers.audio_stream import release_audio_stream
from host.engine.handlers.discord_rpc import (
    DEFAULT_STREAM_HOTKEY,
    DISCORD_DEFAULT_REDIRECT_URI,
    authorize_discord_rpc,
    clear_discord_rpc_credentials,
    disconnect_discord_rpc,
    get_discord_rpc_credentials,
    get_discord_status,
    get_discord_stream_config,
    has_discord_rpc_credentials,
    set_discord_rpc_credentials,
    set_discord_stream_config,
)
from host.engine.handlers.spotify_controller import (
    SPOTIFY_DEFAULT_REDIRECT_URI,
    authorize_spotify_oauth2,
    clear_spotify_credentials,
    get_spotify_credentials,
    get_spotify_status,
    has_spotify_credentials,
    set_spotify_credentials,
)
from host.engine.handlers.unlock import (
    has_unlock_pin,
    set_unlock_pin,
    clear_unlock_pin,
    is_elevated_admin,
    relaunch_as_admin,
)
from host.core.autostart import (
    is_autostart_enabled,
    enable_autostart,
    disable_autostart,
    create_desktop_shortcut,
)
from pathlib import Path
from host.core.updater import build_host_restart_command, perform_resilient_update
from host.transport.network_utils import (
    StartupDiagnostic,
    StartupErrorKind,
    TailscaleUnavailableError,
    classify_startup_error,
    get_tailscale_ip,
)
from host.transport.server import create_app, prepare_tls_server_startup

logger = logging.getLogger("RemoteControler.GUI")

# Paleta de colores Dark Theme
BG_COLOR = "#090A0F"
CARD_BG = "#11141C"
CARD_BORDER = "#1E2230"
ACCENT_PRIMARY = "#6366F1"  # Indigo
ACCENT_HOVER = "#4F46E5"
TEXT_PRIMARY = "#F8FAFC"
TEXT_SECONDARY = "#94A3B8"
COLOR_SUCCESS = "#10B981"  # Esmeralda
COLOR_DANGER = "#EF4444"   # Rojo
COLOR_WARNING = "#F59E0B"  # Ámbar


class HostDashboardApp:
    """Ventana principal del panel de control de RemoteControler."""

    TAILSCALE_RETRY_INTERVAL_MS = 3000

    def __init__(self, root: tk.Tk, minimized: bool = False, dev_mode: bool = False) -> None:
        self.root = root
        self.minimized = minimized
        self.dev_mode = dev_mode

        self.config = HostConfig()
        self.device_store = TrustedDeviceStore()
        self.pairing_manager = PairingManager(self.device_store)

        # Variables de estado del servidor
        self.server_thread: Optional[threading.Thread] = None
        self.uvicorn_server: Optional[uvicorn.Server] = None
        self.is_running = False
        self.server_ip: Optional[str] = "127.0.0.1" if dev_mode else get_tailscale_ip()
        self.server_port = int(self.config.get("port", 8443))
        self._tls_key_path: Optional[Path] = None
        self._tls_fingerprint: Optional[str] = None
        self._waiting_for_tailscale = False
        self._tailscale_retry_after_id: Optional[str] = None
        self._tailscale_probe_in_flight = False
        self._tailscale_probe_result: Optional[Tuple[bool, Optional[str]]] = None
        self._startup_error: Optional[StartupDiagnostic] = None
        self._is_closing = False

        self.is_admin = is_elevated_admin()
        self._qr_image_ref = None  # Evitar recolección de basura en Tkinter

        self._setup_window()
        self._build_ui()
        self._start_server()

        if self.minimized:
            self.root.iconify()

    def _setup_window(self) -> None:
        self.root.title("RemoteControler - Panel de Control Host")
        self.root.geometry("760x810")
        self.root.minsize(720, 740)
        self.root.configure(bg=BG_COLOR)

        # Configurar estilos ttk oscuros
        style = ttk.Style()
        style.theme_use("clam")

        style.configure(".", background=BG_COLOR, foreground=TEXT_PRIMARY)
        style.configure("TFrame", background=BG_COLOR)
        style.configure("Card.TFrame", background=CARD_BG, relief="flat")
        style.configure("TLabel", background=BG_COLOR, foreground=TEXT_PRIMARY, font=("Segoe UI", 10))
        style.configure("Card.TLabel", background=CARD_BG, foreground=TEXT_PRIMARY, font=("Segoe UI", 10))
        style.configure("CardTitle.TLabel", background=CARD_BG, foreground=TEXT_PRIMARY, font=("Segoe UI", 12, "bold"))
        style.configure("CardMuted.TLabel", background=CARD_BG, foreground=TEXT_SECONDARY, font=("Segoe UI", 9))

        # Botones personalizados
        style.configure(
            "Primary.TButton",
            background=ACCENT_PRIMARY,
            foreground="#FFFFFF",
            font=("Segoe UI", 10, "bold"),
            padding=(12, 6),
            borderwidth=0,
        )
        style.map("Primary.TButton", background=[("active", ACCENT_HOVER)])

        style.configure(
            "Danger.TButton",
            background=COLOR_DANGER,
            foreground="#FFFFFF",
            font=("Segoe UI", 9, "bold"),
            padding=(8, 4),
            borderwidth=0,
        )
        style.map("Danger.TButton", background=[("active", "#DC2626")])

        # Checkbuttons oscuros
        style.configure(
            "Card.TCheckbutton",
            background=CARD_BG,
            foreground=TEXT_PRIMARY,
            font=("Segoe UI", 10),
            focuscolor=CARD_BG,
        )

        # Treeview oscuro para dispositivos vinculados
        style.configure(
            "Treeview",
            background="#0F1117",
            foreground=TEXT_PRIMARY,
            fieldbackground="#0F1117",
            font=("Segoe UI", 9),
            rowheight=26,
            borderwidth=0,
        )
        style.configure(
            "Treeview.Heading",
            background="#1E2230",
            foreground=TEXT_PRIMARY,
            font=("Segoe UI", 9, "bold"),
            relief="flat",
        )
        style.map("Treeview.Heading", background=[("active", "#2D3446")])

        self.root.protocol("WM_DELETE_WINDOW", self._on_close)

    def _build_ui(self) -> None:
        main_container = ttk.Frame(self.root, padding=20)
        main_container.pack(fill="both", expand=True)

        # 1. Cabecera principal
        header_frame = ttk.Frame(main_container)
        header_frame.pack(fill="x", pady=(0, 16))

        title_lbl = tk.Label(
            header_frame,
            text="RemoteControler Host",
            font=("Segoe UI", 18, "bold"),
            fg=TEXT_PRIMARY,
            bg=BG_COLOR,
        )
        title_lbl.pack(side="left")

        self.status_badge = tk.Label(
            header_frame,
            text="Iniciando...",
            font=("Segoe UI", 9, "bold"),
            fg=COLOR_WARNING,
            bg="#231B0A",
            padx=10,
            pady=4,
            relief="flat",
        )
        self.status_badge.pack(side="right")

        # 2. Tarjeta: Estado del Servidor
        server_card = self._create_card(main_container, "Servidor y Conexión")

        info_grid = ttk.Frame(server_card, style="Card.TFrame")
        info_grid.pack(fill="x", padx=14, pady=(6, 12))

        ttk.Label(info_grid, text="Endpoint de red:", style="CardMuted.TLabel").grid(row=0, column=0, sticky="w", pady=2)
        endpoint_text = f"{self.server_ip}:{self.server_port}" if self.server_ip else f"Esperando Tailscale (:{self.server_port})"
        self.lbl_endpoint = ttk.Label(info_grid, text=endpoint_text, style="Card.TLabel", font=("Consolas", 10, "bold"))
        self.lbl_endpoint.grid(row=0, column=1, sticky="w", padx=10, pady=2)

        ttk.Label(info_grid, text="Modo de red:", style="CardMuted.TLabel").grid(row=1, column=0, sticky="w", pady=2)
        mode_text = "Tailscale Zero-Trust" if not self.dev_mode else "Modo Desarrollo Local (127.0.0.1)"
        ttk.Label(info_grid, text=mode_text, style="Card.TLabel").grid(row=1, column=1, sticky="w", padx=10, pady=2)

        ttk.Label(info_grid, text="Cifrado TLS:", style="CardMuted.TLabel").grid(row=2, column=0, sticky="w", pady=2)
        self.lbl_tls_status = tk.Label(
            info_grid,
            text="Preparando certificado X.509...",
            fg=COLOR_WARNING,
            bg=CARD_BG,
            font=("Segoe UI", 9, "bold"),
        )
        self.lbl_tls_status.grid(row=2, column=1, sticky="w", padx=10, pady=2)

        ttk.Label(info_grid, text="PIN de desbloqueo:", style="CardMuted.TLabel").grid(row=3, column=0, sticky="w", pady=2)
        self.lbl_pin_status = ttk.Label(info_grid, text="Comprobando...", style="Card.TLabel")
        self.lbl_pin_status.grid(row=3, column=1, sticky="w", padx=10, pady=2)
        self._update_pin_status_label()

        ttk.Label(info_grid, text="Permisos de Windows:", style="CardMuted.TLabel").grid(row=4, column=0, sticky="w", pady=2)
        perm_text = "Administrador (Elevado - Desbloqueo Total)" if self.is_admin else "Usuario Estándar (Sin elevación)"
        perm_color = COLOR_SUCCESS if self.is_admin else COLOR_WARNING
        self.lbl_perms = tk.Label(info_grid, text=perm_text, fg=perm_color, bg=CARD_BG, font=("Segoe UI", 9, "bold"))
        self.lbl_perms.grid(row=4, column=1, sticky="w", padx=10, pady=2)

        ttk.Label(info_grid, text="Discord RPC:", style="CardMuted.TLabel").grid(row=5, column=0, sticky="w", pady=2)
        self.lbl_discord_status = tk.Label(
            info_grid,
            text="Comprobando...",
            fg=TEXT_SECONDARY,
            bg=CARD_BG,
            font=("Segoe UI", 9, "bold"),
        )
        self.lbl_discord_status.grid(row=5, column=1, sticky="w", padx=10, pady=2)
        self._update_discord_status_label()

        ttk.Label(info_grid, text="Spotify API:", style="CardMuted.TLabel").grid(row=6, column=0, sticky="w", pady=2)
        self.lbl_spotify_status = tk.Label(
            info_grid,
            text="Comprobando...",
            fg=TEXT_SECONDARY,
            bg=CARD_BG,
            font=("Segoe UI", 9, "bold"),
        )
        self.lbl_spotify_status.grid(row=6, column=1, sticky="w", padx=10, pady=2)
        self._update_spotify_status_label()

        # Banner de recuperación de arranque TLS (visible únicamente cuando hay error de inicio)
        self._startup_error_bar = tk.Frame(
            server_card,
            bg="#2A0B0B",
            highlightbackground=COLOR_DANGER,
            highlightthickness=1,
        )
        self.lbl_startup_error_detail = tk.Label(
            self._startup_error_bar,
            text="",
            fg="#FCA5A5",
            bg="#2A0B0B",
            font=("Segoe UI", 9, "bold"),
            anchor="w",
            justify="left",
            wraplength=520,
        )
        self.lbl_startup_error_detail.pack(side="left", fill="x", expand=True, padx=(10, 8), pady=6)

        self.btn_retry_start = tk.Button(
            self._startup_error_bar,
            text="Reintentar inicio",
            command=self._retry_server_start,
            bg=COLOR_WARNING,
            fg="#111827",
            activebackground="#D97706",
            activeforeground="#FFFFFF",
            font=("Segoe UI", 9, "bold"),
            relief="flat",
            padx=10,
            pady=4,
            cursor="hand2",
        )
        self.btn_retry_start.pack(side="right", padx=(0, 8), pady=5)

        # Botonera de acciones de servidor
        self._btn_row = ttk.Frame(server_card, style="Card.TFrame")
        self._btn_row.pack(fill="x", padx=14, pady=(0, 6))
        btn_row = self._btn_row

        self.btn_toggle_server = tk.Button(
            btn_row,
            text="Detener Servidor",
            command=self._toggle_server,
            bg=COLOR_DANGER,
            fg="#FFFFFF",
            activebackground="#DC2626",
            activeforeground="#FFFFFF",
            font=("Segoe UI", 9, "bold"),
            relief="flat",
            padx=10,
            pady=6,
            cursor="hand2",
        )
        self.btn_toggle_server.pack(side="left", padx=(0, 6))

        btn_qr = tk.Button(
            btn_row,
            text="Vincular nuevo teléfono (QR)",
            command=self._show_pairing_qr_dialog,
            bg=ACCENT_PRIMARY,
            fg="#FFFFFF",
            activebackground=ACCENT_HOVER,
            activeforeground="#FFFFFF",
            font=("Segoe UI", 9, "bold"),
            relief="flat",
            padx=10,
            pady=6,
            cursor="hand2",
        )
        btn_qr.pack(side="left", padx=3)

        btn_pin = tk.Button(
            btn_row,
            text="Configurar PIN",
            command=self._show_pin_dialog,
            bg="#2E384D",
            fg="#FFFFFF",
            activebackground="#3D4B66",
            activeforeground="#FFFFFF",
            font=("Segoe UI", 9),
            relief="flat",
            padx=10,
            pady=6,
            cursor="hand2",
        )
        btn_pin.pack(side="left", padx=3)

        self.btn_update = tk.Button(
            btn_row,
            text="Actualizar Servidor",
            command=self._on_update_server_clicked,
            bg="#0D9488",
            fg="#FFFFFF",
            activebackground="#0F766E",
            activeforeground="#FFFFFF",
            font=("Segoe UI", 9, "bold"),
            relief="flat",
            padx=10,
            pady=6,
            cursor="hand2",
        )
        self.btn_update.pack(side="left", padx=3)

        btn_row_secondary = ttk.Frame(server_card, style="Card.TFrame")
        btn_row_secondary.pack(fill="x", padx=14, pady=(0, 12))

        btn_discord = tk.Button(
            btn_row_secondary,
            text="Configurar Discord RPC",
            command=self._show_discord_rpc_dialog,
            bg="#5865F2",
            fg="#FFFFFF",
            activebackground="#4752C4",
            activeforeground="#FFFFFF",
            font=("Segoe UI", 9, "bold"),
            relief="flat",
            padx=10,
            pady=5,
            cursor="hand2",
        )
        btn_discord.pack(side="left", padx=(0, 6))

        btn_discord_check = tk.Button(
            btn_row_secondary,
            text="Comprobar Discord",
            command=self._update_discord_status_label,
            bg="#1E2230",
            fg=TEXT_SECONDARY,
            activebackground="#2A3144",
            activeforeground=TEXT_PRIMARY,
            font=("Segoe UI", 9),
            relief="flat",
            padx=10,
            pady=5,
            cursor="hand2",
        )
        btn_discord_check.pack(side="left", padx=(0, 6))

        btn_spotify = tk.Button(
            btn_row_secondary,
            text="Configurar Spotify",
            command=self._show_spotify_dialog,
            bg="#1DB954",
            fg="#09130D",
            activebackground="#1AA34A",
            activeforeground="#09130D",
            font=("Segoe UI", 9, "bold"),
            relief="flat",
            padx=10,
            pady=5,
            cursor="hand2",
        )
        btn_spotify.pack(side="left", padx=(0, 6))

        if not self.is_admin:
            self.btn_elevate = tk.Button(
                btn_row_secondary,
                text="🛡️ Ejecutar como Admin",
                command=self._relaunch_admin,
                bg="#D97706",
                fg="#FFFFFF",
                activebackground="#B45309",
                activeforeground="#FFFFFF",
                font=("Segoe UI", 9, "bold"),
                relief="flat",
                padx=10,
                pady=5,
                cursor="hand2",
            )
            self.btn_elevate.pack(side="left")

        # 3. Tarjeta: Preferencias y Persistencia
        prefs_card = self._create_card(main_container, "Preferencias de Sesión y Arranque")

        self.var_keep_session = tk.BooleanVar(value=self.config.keep_session_open)
        chk_keep = ttk.Checkbutton(
            prefs_card,
            text="Mantener sesión abierta permanentemente (Reconexión automática instantánea)",
            variable=self.var_keep_session,
            command=self._on_keep_session_toggle,
            style="Card.TCheckbutton",
        )
        chk_keep.pack(anchor="w", padx=14, pady=6)

        self.var_auto_start = tk.BooleanVar(value=is_autostart_enabled() or self.config.auto_start)
        chk_autostart = ttk.Checkbutton(
            prefs_card,
            text="Iniciar automáticamente al encender el PC (Inicio minimizado)",
            variable=self.var_auto_start,
            command=self._on_auto_start_toggle,
            style="Card.TCheckbutton",
        )
        chk_autostart.pack(anchor="w", padx=14, pady=(0, 10))

        prefs_btn_row = ttk.Frame(prefs_card, style="Card.TFrame")
        prefs_btn_row.pack(fill="x", padx=14, pady=(0, 12))

        btn_shortcut = tk.Button(
            prefs_btn_row,
            text="📌 Crear Acceso Directo en Escritorio",
            command=self._create_desktop_shortcut,
            bg="#1E2230",
            fg=TEXT_PRIMARY,
            activebackground="#2A3144",
            activeforeground="#FFFFFF",
            font=("Segoe UI", 9),
            relief="flat",
            padx=10,
            pady=4,
            cursor="hand2",
        )
        btn_shortcut.pack(side="left", padx=(0, 8))

        # 4. Tarjeta: Dispositivos Móviles Autorizados
        devices_card = self._create_card(main_container, "Teléfonos y Dispositivos Vinculados")

        table_frame = ttk.Frame(devices_card, style="Card.TFrame")
        table_frame.pack(fill="both", expand=True, padx=14, pady=(6, 10))

        columns = ("label", "device_id", "registered_at")
        self.device_tree = ttk.Treeview(table_frame, columns=columns, show="headings", height=5)
        self.device_tree.heading("label", text="Nombre / Teléfono")
        self.device_tree.heading("device_id", text="Device ID")
        self.device_tree.heading("registered_at", text="Fecha de Vinculación")

        self.device_tree.column("label", width=160, anchor="w")
        self.device_tree.column("device_id", width=220, anchor="w")
        self.device_tree.column("registered_at", width=140, anchor="center")
        self.device_tree.pack(fill="both", expand=True, side="left")

        scrollbar = ttk.Scrollbar(table_frame, orient="vertical", command=self.device_tree.yview)
        self.device_tree.configure(yscrollcommand=scrollbar.set)
        scrollbar.pack(side="right", fill="y")

        dev_btn_row = ttk.Frame(devices_card, style="Card.TFrame")
        dev_btn_row.pack(fill="x", padx=14, pady=(0, 12))

        btn_revoke = tk.Button(
            dev_btn_row,
            text="Revocar Dispositivo Seleccionado",
            command=self._revoke_selected_device,
            bg="#7F1D1D",
            fg="#FCA5A5",
            activebackground="#991B1B",
            activeforeground="#FFFFFF",
            font=("Segoe UI", 9, "bold"),
            relief="flat",
            padx=10,
            pady=4,
            cursor="hand2",
        )
        btn_revoke.pack(side="left")

        btn_refresh = tk.Button(
            dev_btn_row,
            text="Actualizar Lista",
            command=self._refresh_device_list,
            bg="#1E2230",
            fg=TEXT_SECONDARY,
            activebackground="#2A3144",
            activeforeground=TEXT_PRIMARY,
            font=("Segoe UI", 9),
            relief="flat",
            padx=10,
            pady=4,
            cursor="hand2",
        )
        btn_refresh.pack(side="right")

        self._refresh_device_list()

    def _create_card(self, parent: ttk.Frame, title: str) -> ttk.Frame:
        """Genera un contenedor tipo tarjeta con borde sutil."""
        card = tk.Frame(parent, bg=CARD_BG, highlightbackground=CARD_BORDER, highlightthickness=1)
        card.pack(fill="x", pady=6)

        title_lbl = tk.Label(card, text=title, font=("Segoe UI", 11, "bold"), fg=TEXT_PRIMARY, bg=CARD_BG)
        title_lbl.pack(anchor="w", padx=14, pady=(10, 4))
        return card

    def _update_pin_status_label(self) -> None:
        if has_unlock_pin():
            self.lbl_pin_status.config(text="Configurado y Cifrado (DPAPI)", foreground=COLOR_SUCCESS)
        else:
            self.lbl_pin_status.config(text="Sin configurar (usa contraseña de Windows)", foreground=TEXT_SECONDARY)

    def _update_discord_status_label(self) -> None:
        """Consulta el estado real de Discord RPC en segundo plano sin congelar la GUI."""
        def _probe():
            try:
                st = get_discord_status()
                if st.get("rpc_connected"):
                    ch = st.get("channel_name")
                    text = f"Conectado (RPC Vivo • {ch})" if ch else "Conectado (RPC Vivo)"
                    color = COLOR_SUCCESS
                elif st.get("rpc_configured"):
                    if st.get("discord_running"):
                        text = "Configurado (Falta autorizar / reconectar)"
                        color = COLOR_WARNING
                    else:
                        text = "Enlazado en DPAPI (Discord cerrado)"
                        color = TEXT_SECONDARY
                else:
                    text = "Sin configurar (Modo Atajos)"
                    color = TEXT_SECONDARY
            except Exception:
                text = "Sin configurar (Modo Atajos)"
                color = TEXT_SECONDARY

            def _apply():
                try:
                    if self.root.winfo_exists():
                        self.lbl_discord_status.config(text=text, fg=color)
                except Exception as _exc:

                    logger.debug("Excepción controlada en gui: %s", type(_exc).__name__)

            try:
                self.root.after(0, _apply)
            except Exception as _exc:

                logger.debug("Excepción controlada en gui: %s", type(_exc).__name__)

        threading.Thread(target=_probe, daemon=True).start()

    def _show_discord_rpc_dialog(self) -> Optional[tk.Toplevel]:
        """Diálogo modal para configurar, cifrar en DPAPI y autorizar Discord Local RPC."""
        try:
            try:
                existing = get_discord_rpc_credentials() or {}
            except Exception as cred_err:
                logger.warning("No se pudieron leer credenciales previas de Discord RPC: %s", cred_err)
                existing = {}

            try:
                stream_cfg = get_discord_stream_config()
            except Exception as sc_err:
                logger.warning("No se pudo leer configuración de transmisión de Discord: %s", sc_err)
                stream_cfg = {"stream_hotkey": DEFAULT_STREAM_HOTKEY}

            dlg = tk.Toplevel(self.root)
            dlg.title("Configuración de Discord RPC (DPAPI)")
            dlg.geometry("540x560")
            dlg.minsize(510, 535)
            dlg.configure(bg=CARD_BG)
            dlg.transient(self.root)
            dlg.grab_set()

            content = tk.Frame(dlg, bg=CARD_BG)
            content.pack(fill="both", expand=True, padx=20, pady=16)

            tk.Label(
                content,
                text="Enlace Discord Local RPC",
                font=("Segoe UI", 12, "bold"),
                fg=TEXT_PRIMARY,
                bg=CARD_BG,
            ).pack(anchor="w", pady=(0, 4))

            tk.Label(
                content,
                text=(
                    "Crea una app en discord.com/developers/applications -> OAuth2,\n"
                    "añade Redirect URI http://127.0.0.1 y pega tu Client ID y Client Secret.\n"
                    "Todo se cifra localmente con Windows DPAPI y el token se renueva solo."
                ),
                font=("Segoe UI", 9),
                fg=TEXT_SECONDARY,
                bg=CARD_BG,
                justify="left",
                wraplength=470,
            ).pack(anchor="w", pady=(0, 12))

            # Campo Client ID
            tk.Label(
                content,
                text="Client ID:",
                font=("Segoe UI", 9, "bold"),
                fg=TEXT_PRIMARY,
                bg=CARD_BG,
            ).pack(anchor="w", pady=(2, 2))
            entry_id = tk.Entry(
                content,
                font=("Consolas", 10),
                bg="#0F1117",
                fg=TEXT_PRIMARY,
                insertbackground=TEXT_PRIMARY,
                relief="flat",
                highlightthickness=1,
                highlightbackground=CARD_BORDER,
                highlightcolor=ACCENT_PRIMARY,
            )
            entry_id.pack(fill="x", ipady=5, pady=(0, 10))
            if existing.get("client_id"):
                entry_id.insert(0, str(existing["client_id"]))

            # Campo Client Secret (oculto con '*' + botón Ver/Ocultar)
            tk.Label(
                content,
                text="Client Secret:",
                font=("Segoe UI", 9, "bold"),
                fg=TEXT_PRIMARY,
                bg=CARD_BG,
            ).pack(anchor="w", pady=(2, 2))
            secret_row = tk.Frame(content, bg=CARD_BG)
            secret_row.pack(fill="x", pady=(0, 10))

            entry_secret = tk.Entry(
                secret_row,
                show="*",
                font=("Consolas", 10),
                bg="#0F1117",
                fg=TEXT_PRIMARY,
                insertbackground=TEXT_PRIMARY,
                relief="flat",
                highlightthickness=1,
                highlightbackground=CARD_BORDER,
                highlightcolor=ACCENT_PRIMARY,
            )
            entry_secret.pack(side="left", fill="x", expand=True, ipady=5)
            if existing.get("client_secret"):
                entry_secret.insert(0, str(existing["client_secret"]))

            secret_visible = {"shown": False}

            def _toggle_secret_visibility() -> None:
                secret_visible["shown"] = not secret_visible["shown"]
                entry_secret.config(show="" if secret_visible["shown"] else "*")
                btn_toggle_secret.config(text="Ocultar" if secret_visible["shown"] else "Ver")

            btn_toggle_secret = tk.Button(
                secret_row,
                text="Ver",
                command=_toggle_secret_visibility,
                bg="#1E2230",
                fg=TEXT_SECONDARY,
                activebackground="#2A3144",
                activeforeground=TEXT_PRIMARY,
                font=("Segoe UI", 9),
                relief="flat",
                padx=10,
                pady=4,
                cursor="hand2",
            )
            btn_toggle_secret.pack(side="right", padx=(8, 0))

            # Campo Redirect URI (por defecto http://127.0.0.1)
            tk.Label(
                content,
                text="Redirect URI:",
                font=("Segoe UI", 9, "bold"),
                fg=TEXT_PRIMARY,
                bg=CARD_BG,
            ).pack(anchor="w", pady=(2, 2))
            entry_redirect = tk.Entry(
                content,
                font=("Consolas", 10),
                bg="#0F1117",
                fg=TEXT_PRIMARY,
                insertbackground=TEXT_PRIMARY,
                relief="flat",
                highlightthickness=1,
                highlightbackground=CARD_BORDER,
                highlightcolor=ACCENT_PRIMARY,
            )
            entry_redirect.pack(fill="x", ipady=5, pady=(0, 10))
            entry_redirect.insert(0, str(existing.get("redirect_uri") or DISCORD_DEFAULT_REDIRECT_URI))

            # Campo Atajo de Go Live (Alternar transmisión)
            tk.Label(
                content,
                text="Atajo de Go Live (Alternar transmisión):",
                font=("Segoe UI", 9, "bold"),
                fg=TEXT_PRIMARY,
                bg=CARD_BG,
            ).pack(anchor="w", pady=(2, 2))
            entry_stream_hotkey = tk.Entry(
                content,
                font=("Consolas", 10),
                bg="#0F1117",
                fg=TEXT_PRIMARY,
                insertbackground=TEXT_PRIMARY,
                relief="flat",
                highlightthickness=1,
                highlightbackground=CARD_BORDER,
                highlightcolor=ACCENT_PRIMARY,
            )
            entry_stream_hotkey.pack(fill="x", ipady=5, pady=(0, 3))
            entry_stream_hotkey.insert(0, str(stream_cfg.get("stream_hotkey") or DEFAULT_STREAM_HOTKEY))

            tk.Label(
                content,
                text="Debe coincidir con Discord → Ajustes → Atajos de teclado → Alternar transmisión.",
                font=("Segoe UI", 8),
                fg=TEXT_SECONDARY,
                bg=CARD_BG,
                justify="left",
                wraplength=470,
            ).pack(anchor="w", pady=(0, 10))

            # Área de estado / error visible dentro del propio modal
            status_frame = tk.Frame(
                content,
                bg="#0F1117",
                highlightbackground=CARD_BORDER,
                highlightthickness=1,
            )
            status_frame.pack(fill="x", pady=(0, 14))

            has_creds = bool(existing.get("client_id"))
            initial_status = (
                "Estado: Credenciales cifradas en Windows DPAPI listas."
                if has_creds
                else "Estado: Sin configurar (operando en modo básico de atajos)."
            )
            lbl_dlg_status = tk.Label(
                status_frame,
                text=initial_status,
                font=("Segoe UI", 9, "bold"),
                fg=COLOR_SUCCESS if has_creds else TEXT_SECONDARY,
                bg="#0F1117",
                justify="left",
                wraplength=455,
                anchor="w",
            )
            lbl_dlg_status.pack(fill="x", padx=10, pady=8)

            def _set_modal_status(msg: str, color: str) -> None:
                try:
                    if dlg.winfo_exists():
                        lbl_dlg_status.config(text=msg, fg=color)
                except Exception as _exc:

                    logger.debug("Excepción controlada en gui: %s", type(_exc).__name__)

            # Fila de botones de acción
            btn_box = tk.Frame(content, bg=CARD_BG)
            btn_box.pack(fill="x", pady=(2, 0))

            def _save_only() -> None:
                try:
                    cid = entry_id.get().strip()
                    csec = entry_secret.get().strip() or None
                    redirect = entry_redirect.get().strip() or DISCORD_DEFAULT_REDIRECT_URI
                    raw_hotkey = entry_stream_hotkey.get().strip() or DEFAULT_STREAM_HOTKEY

                    saved_stream = set_discord_stream_config(stream_hotkey=raw_hotkey)
                    entry_stream_hotkey.delete(0, tk.END)
                    entry_stream_hotkey.insert(0, str(saved_stream["stream_hotkey"]))

                    if cid:
                        set_discord_rpc_credentials(
                            client_id=cid,
                            client_secret=csec,
                            redirect_uri=redirect,
                        )
                        self._update_discord_status_label()
                        _set_modal_status(
                            f"Credenciales DPAPI y atajo Go Live ({saved_stream['stream_hotkey'].upper()}) guardados.",
                            COLOR_SUCCESS,
                        )
                    else:
                        self._update_discord_status_label()
                        _set_modal_status(
                            f"Atajo Go Live guardado ({saved_stream['stream_hotkey'].upper()}). Añade Client ID si deseas RPC.",
                            COLOR_SUCCESS,
                        )
                except Exception as exc:
                    logger.error("Error guardando configuración de Discord: %s", exc, exc_info=True)
                    _set_modal_status(f"Error al guardar: {exc}", COLOR_DANGER)

            def _save_and_authorize() -> None:
                try:
                    cid = entry_id.get().strip()
                    csec = entry_secret.get().strip()
                    redirect = entry_redirect.get().strip() or DISCORD_DEFAULT_REDIRECT_URI
                    raw_hotkey = entry_stream_hotkey.get().strip() or DEFAULT_STREAM_HOTKEY
                    if not cid or not csec:
                        _set_modal_status(
                            "Introduce Client ID y Client Secret para autorizar con Discord.",
                            COLOR_WARNING,
                        )
                        return

                    saved_stream = set_discord_stream_config(stream_hotkey=raw_hotkey)
                    entry_stream_hotkey.delete(0, tk.END)
                    entry_stream_hotkey.insert(0, str(saved_stream["stream_hotkey"]))

                    btn_auth.config(state="disabled", text="Autorizando...")
                    btn_save.config(state="disabled")
                    _set_modal_status(
                        "Esperando autorización: acepta la ventana emergente dentro de Discord Desktop...",
                        COLOR_WARNING,
                    )

                    def _run_auth() -> None:
                        try:
                            res = authorize_discord_rpc(
                                client_id=cid,
                                client_secret=csec,
                                redirect_uri=redirect,
                                timeout_seconds=45.0,
                            )
                            uname = res.get("username", "Usuario")

                            def _on_ok() -> None:
                                self._update_discord_status_label()
                                if dlg.winfo_exists():
                                    btn_auth.config(state="normal", text="Autorizar con Discord")
                                    btn_save.config(state="normal")
                                    _set_modal_status(
                                        f"Conectado y autorizado como {uname}. Tokens cifrados en DPAPI.",
                                        COLOR_SUCCESS,
                                    )

                            self.root.after(0, _on_ok)
                        except Exception as exc:
                            logger.error("Error autorizando Discord RPC: %s", exc, exc_info=True)
                            err_txt = str(exc)

                            def _on_err() -> None:
                                self._update_discord_status_label()
                                if dlg.winfo_exists():
                                    btn_auth.config(state="normal", text="Autorizar con Discord")
                                    btn_save.config(state="normal")
                                    _set_modal_status(f"Error de autorización: {err_txt}", COLOR_DANGER)

                            self.root.after(0, _on_err)

                    threading.Thread(target=_run_auth, daemon=True).start()
                except Exception as exc:
                    logger.error("Error iniciando flujo de autorización Discord RPC: %s", exc, exc_info=True)
                    _set_modal_status(f"Error iniciando autorización: {exc}", COLOR_DANGER)

            def _remove_creds() -> None:
                try:
                    if not has_discord_rpc_credentials():
                        _set_modal_status("No hay credenciales de Discord RPC guardadas para eliminar.", TEXT_SECONDARY)
                        return
                    if messagebox.askyesno(
                        "Eliminar credenciales",
                        "¿Deseas eliminar las credenciales de Discord RPC cifradas en DPAPI?",
                        parent=dlg,
                    ):
                        clear_discord_rpc_credentials()
                        entry_id.delete(0, tk.END)
                        entry_secret.delete(0, tk.END)
                        entry_redirect.delete(0, tk.END)
                        entry_redirect.insert(0, DISCORD_DEFAULT_REDIRECT_URI)
                        self._update_discord_status_label()
                        _set_modal_status("Credenciales de Discord RPC eliminadas de forma segura.", COLOR_WARNING)
                except Exception as exc:
                    logger.error("Error eliminando credenciales Discord RPC: %s", exc, exc_info=True)
                    _set_modal_status(f"Error al eliminar credenciales: {exc}", COLOR_DANGER)

            btn_save = tk.Button(
                btn_box,
                text="Guardar",
                command=_save_only,
                bg="#2E384D",
                fg="#FFFFFF",
                activebackground="#3D4B66",
                activeforeground="#FFFFFF",
                font=("Segoe UI", 9, "bold"),
                relief="flat",
                padx=12,
                pady=6,
                cursor="hand2",
            )
            btn_save.pack(side="left", padx=(0, 6))

            btn_auth = tk.Button(
                btn_box,
                text="Autorizar con Discord",
                command=_save_and_authorize,
                bg="#5865F2",
                fg="#FFFFFF",
                activebackground="#4752C4",
                activeforeground="#FFFFFF",
                font=("Segoe UI", 9, "bold"),
                relief="flat",
                padx=12,
                pady=6,
                cursor="hand2",
            )
            btn_auth.pack(side="left", padx=(0, 6))

            btn_del = tk.Button(
                btn_box,
                text="Eliminar credenciales",
                command=_remove_creds,
                bg="#7F1D1D",
                fg="#FCA5A5",
                activebackground="#991B1B",
                activeforeground="#FFFFFF",
                font=("Segoe UI", 9),
                relief="flat",
                padx=10,
                pady=6,
                cursor="hand2",
            )
            btn_del.pack(side="left")

            btn_cancel = tk.Button(
                btn_box,
                text="Cerrar",
                command=dlg.destroy,
                bg="#1E2230",
                fg=TEXT_SECONDARY,
                activebackground="#2A3144",
                activeforeground=TEXT_PRIMARY,
                font=("Segoe UI", 9),
                relief="flat",
                padx=10,
                pady=6,
                cursor="hand2",
            )
            btn_cancel.pack(side="right")

            return dlg
        except Exception as exc:
            logger.error("Error construyendo diálogo de Discord RPC: %s", exc, exc_info=True)
            messagebox.showerror(
                "Error en Discord RPC",
                f"No se pudo abrir la configuración de Discord RPC:\n{exc}",
                parent=self.root,
            )
            return None

    def _update_spotify_status_label(self) -> None:
        """Consulta el estado real de Spotify API en segundo plano sin bloquear la GUI."""
        def _probe():
            try:
                st = get_spotify_status()
                if st.get("connected"):
                    dev = st.get("device_name")
                    text = f"Conectado (API Viva • {dev})" if dev else "Conectado (API Viva)"
                    color = COLOR_SUCCESS
                elif st.get("configured"):
                    text = "Configurado (Falta autorizar / reconectar)"
                    color = COLOR_WARNING
                else:
                    text = "Sin configurar (Modo Básico)"
                    color = TEXT_SECONDARY
            except Exception:
                text = "Sin configurar (Modo Básico)"
                color = TEXT_SECONDARY

            def _apply():
                try:
                    if self.root.winfo_exists():
                        self.lbl_spotify_status.config(text=text, fg=color)
                except Exception as _exc:

                    logger.debug("Excepción controlada en gui: %s", type(_exc).__name__)

            try:
                self.root.after(0, _apply)
            except Exception as _exc:

                logger.debug("Excepción controlada en gui: %s", type(_exc).__name__)

        threading.Thread(target=_probe, daemon=True).start()

    def _show_spotify_dialog(self) -> Optional[tk.Toplevel]:
        """Diálogo modal para configurar, cifrar en DPAPI y autorizar Spotify Web API."""
        try:
            try:
                existing = get_spotify_credentials() or {}
            except Exception as cred_err:
                logger.warning("No se pudieron leer credenciales previas de Spotify: %s", cred_err)
                existing = {}

            dlg = tk.Toplevel(self.root)
            dlg.title("Configuración de Spotify API (DPAPI)")
            dlg.geometry("540x460")
            dlg.minsize(510, 440)
            dlg.configure(bg=CARD_BG)
            dlg.transient(self.root)
            dlg.grab_set()

            content = tk.Frame(dlg, bg=CARD_BG)
            content.pack(fill="both", expand=True, padx=20, pady=16)

            tk.Label(
                content,
                text="Enlace Spotify Web API",
                font=("Segoe UI", 12, "bold"),
                fg=TEXT_PRIMARY,
                bg=CARD_BG,
            ).pack(anchor="w", pady=(0, 4))

            tk.Label(
                content,
                text=(
                    "Crea una app en developer.spotify.com/dashboard,\n"
                    f"añade Redirect URI {SPOTIFY_DEFAULT_REDIRECT_URI} y pega tu Client ID y Client Secret.\n"
                    "Todo se cifra localmente con Windows DPAPI y el token se renueva silenciosamente."
                ),
                font=("Segoe UI", 9),
                fg=TEXT_SECONDARY,
                bg=CARD_BG,
                justify="left",
                wraplength=470,
            ).pack(anchor="w", pady=(0, 12))

            # Campo Client ID
            tk.Label(
                content,
                text="Client ID:",
                font=("Segoe UI", 9, "bold"),
                fg=TEXT_PRIMARY,
                bg=CARD_BG,
            ).pack(anchor="w", pady=(2, 2))
            entry_id = tk.Entry(
                content,
                font=("Consolas", 10),
                bg="#0F1117",
                fg=TEXT_PRIMARY,
                insertbackground=TEXT_PRIMARY,
                relief="flat",
                highlightthickness=1,
                highlightbackground=CARD_BORDER,
                highlightcolor="#1DB954",
            )
            entry_id.pack(fill="x", ipady=5, pady=(0, 10))
            if existing.get("client_id"):
                entry_id.insert(0, str(existing["client_id"]))

            # Campo Client Secret (show="*" + botón Ver/Ocultar)
            tk.Label(
                content,
                text="Client Secret:",
                font=("Segoe UI", 9, "bold"),
                fg=TEXT_PRIMARY,
                bg=CARD_BG,
            ).pack(anchor="w", pady=(2, 2))
            secret_row = tk.Frame(content, bg=CARD_BG)
            secret_row.pack(fill="x", pady=(0, 10))

            entry_secret = tk.Entry(
                secret_row,
                show="*",
                font=("Consolas", 10),
                bg="#0F1117",
                fg=TEXT_PRIMARY,
                insertbackground=TEXT_PRIMARY,
                relief="flat",
                highlightthickness=1,
                highlightbackground=CARD_BORDER,
                highlightcolor="#1DB954",
            )
            entry_secret.pack(side="left", fill="x", expand=True, ipady=5)
            if existing.get("client_secret"):
                entry_secret.insert(0, str(existing["client_secret"]))

            secret_visible = {"shown": False}

            def _toggle_secret_visibility() -> None:
                secret_visible["shown"] = not secret_visible["shown"]
                entry_secret.config(show="" if secret_visible["shown"] else "*")
                btn_toggle_secret.config(text="Ocultar" if secret_visible["shown"] else "Ver")

            btn_toggle_secret = tk.Button(
                secret_row,
                text="Ver",
                command=_toggle_secret_visibility,
                bg="#1E2230",
                fg=TEXT_SECONDARY,
                activebackground="#2A3144",
                activeforeground=TEXT_PRIMARY,
                font=("Segoe UI", 9),
                relief="flat",
                padx=10,
                pady=4,
                cursor="hand2",
            )
            btn_toggle_secret.pack(side="right", padx=(8, 0))

            # Campo Redirect URI
            tk.Label(
                content,
                text="Redirect URI:",
                font=("Segoe UI", 9, "bold"),
                fg=TEXT_PRIMARY,
                bg=CARD_BG,
            ).pack(anchor="w", pady=(2, 2))
            entry_redirect = tk.Entry(
                content,
                font=("Consolas", 10),
                bg="#0F1117",
                fg=TEXT_PRIMARY,
                insertbackground=TEXT_PRIMARY,
                relief="flat",
                highlightthickness=1,
                highlightbackground=CARD_BORDER,
                highlightcolor="#1DB954",
            )
            entry_redirect.pack(fill="x", ipady=5, pady=(0, 12))
            entry_redirect.insert(0, str(existing.get("redirect_uri") or SPOTIFY_DEFAULT_REDIRECT_URI))

            # Área de estado dentro del modal
            status_frame = tk.Frame(
                content,
                bg="#0F1117",
                highlightbackground=CARD_BORDER,
                highlightthickness=1,
            )
            status_frame.pack(fill="x", pady=(0, 14))

            has_tokens = bool(existing.get("access_token") or existing.get("refresh_token"))
            has_creds = bool(existing.get("client_id"))
            if has_tokens:
                initial_status = "Estado: Spotify autorizado con tokens cifrados en Windows DPAPI."
                initial_color = COLOR_SUCCESS
            elif has_creds:
                initial_status = "Estado: Credenciales guardadas en DPAPI. Falta pulsar 'Autorizar con Spotify'."
                initial_color = COLOR_WARNING
            else:
                initial_status = "Estado: Sin configurar (operando en modo básico multimedia)."
                initial_color = TEXT_SECONDARY

            lbl_dlg_status = tk.Label(
                status_frame,
                text=initial_status,
                font=("Segoe UI", 9, "bold"),
                fg=initial_color,
                bg="#0F1117",
                justify="left",
                wraplength=455,
                anchor="w",
            )
            lbl_dlg_status.pack(fill="x", padx=10, pady=8)

            def _set_modal_status(msg: str, color: str) -> None:
                try:
                    if dlg.winfo_exists():
                        lbl_dlg_status.config(text=msg, fg=color)
                except Exception as _exc:

                    logger.debug("Excepción controlada en gui: %s", type(_exc).__name__)

            btn_box = tk.Frame(content, bg=CARD_BG)
            btn_box.pack(fill="x", pady=(2, 0))

            def _save_only() -> None:
                try:
                    cid = entry_id.get().strip()
                    csec = entry_secret.get().strip() or None
                    redirect = entry_redirect.get().strip() or SPOTIFY_DEFAULT_REDIRECT_URI
                    if not cid:
                        _set_modal_status("Error: El campo Client ID no puede estar vacío.", COLOR_DANGER)
                        return
                    set_spotify_credentials(
                        client_id=cid,
                        client_secret=csec,
                        redirect_uri=redirect,
                    )
                    self._update_spotify_status_label()
                    _set_modal_status(
                        "Credenciales de Spotify cifradas y guardadas en Windows DPAPI.",
                        COLOR_SUCCESS,
                    )
                except Exception as exc:
                    logger.error("Error guardando credenciales de Spotify: %s", exc, exc_info=True)
                    _set_modal_status(f"Error al guardar: {exc}", COLOR_DANGER)

            def _save_and_authorize() -> None:
                try:
                    cid = entry_id.get().strip()
                    csec = entry_secret.get().strip()
                    redirect = entry_redirect.get().strip() or SPOTIFY_DEFAULT_REDIRECT_URI
                    if not cid or not csec:
                        _set_modal_status(
                            "Introduce Client ID y Client Secret para autorizar con Spotify.",
                            COLOR_WARNING,
                        )
                        return

                    btn_auth.config(state="disabled", text="Autorizando...")
                    btn_save.config(state="disabled")
                    _set_modal_status(
                        "Abriendo navegador para autorizar Spotify (escuchando en 127.0.0.1)...",
                        COLOR_WARNING,
                    )

                    def _run_auth() -> None:
                        try:
                            res = authorize_spotify_oauth2(
                                client_id=cid,
                                client_secret=csec,
                                redirect_uri=redirect,
                                timeout_seconds=90.0,
                                open_browser=True,
                            )
                            dname = res.get("display_name", "Usuario Spotify")

                            def _on_ok() -> None:
                                self._update_spotify_status_label()
                                if dlg.winfo_exists():
                                    btn_auth.config(state="normal", text="Autorizar con Spotify")
                                    btn_save.config(state="normal")
                                    _set_modal_status(
                                        f"Conectado y autorizado como {dname}. Tokens cifrados en DPAPI.",
                                        COLOR_SUCCESS,
                                    )

                            self.root.after(0, _on_ok)
                        except Exception as exc:
                            logger.error("Error autorizando Spotify OAuth2: %s", exc, exc_info=True)
                            err_txt = str(exc)

                            def _on_err() -> None:
                                self._update_spotify_status_label()
                                if dlg.winfo_exists():
                                    btn_auth.config(state="normal", text="Autorizar con Spotify")
                                    btn_save.config(state="normal")
                                    _set_modal_status(f"Error de autorización: {err_txt}", COLOR_DANGER)

                            self.root.after(0, _on_err)

                    threading.Thread(target=_run_auth, daemon=True).start()
                except Exception as exc:
                    logger.error("Error iniciando autorización de Spotify: %s", exc, exc_info=True)
                    _set_modal_status(f"Error iniciando autorización: {exc}", COLOR_DANGER)

            def _remove_creds() -> None:
                try:
                    if not has_spotify_credentials():
                        _set_modal_status("No hay credenciales de Spotify guardadas para eliminar.", TEXT_SECONDARY)
                        return
                    if messagebox.askyesno(
                        "Eliminar credenciales",
                        "¿Deseas eliminar las credenciales de Spotify cifradas en DPAPI?",
                        parent=dlg,
                    ):
                        clear_spotify_credentials()
                        entry_id.delete(0, tk.END)
                        entry_secret.delete(0, tk.END)
                        entry_redirect.delete(0, tk.END)
                        entry_redirect.insert(0, SPOTIFY_DEFAULT_REDIRECT_URI)
                        self._update_spotify_status_label()
                        _set_modal_status("Credenciales de Spotify eliminadas de forma segura.", COLOR_WARNING)
                except Exception as exc:
                    logger.error("Error eliminando credenciales de Spotify: %s", exc, exc_info=True)
                    _set_modal_status(f"Error al eliminar credenciales: {exc}", COLOR_DANGER)

            btn_save = tk.Button(
                btn_box,
                text="Guardar",
                command=_save_only,
                bg="#2E384D",
                fg="#FFFFFF",
                activebackground="#3D4B66",
                activeforeground="#FFFFFF",
                font=("Segoe UI", 9, "bold"),
                relief="flat",
                padx=12,
                pady=6,
                cursor="hand2",
            )
            btn_save.pack(side="left", padx=(0, 6))

            btn_auth = tk.Button(
                btn_box,
                text="Autorizar con Spotify",
                command=_save_and_authorize,
                bg="#1DB954",
                fg="#09130D",
                activebackground="#1AA34A",
                activeforeground="#09130D",
                font=("Segoe UI", 9, "bold"),
                relief="flat",
                padx=12,
                pady=6,
                cursor="hand2",
            )
            btn_auth.pack(side="left", padx=(0, 6))

            btn_del = tk.Button(
                btn_box,
                text="Eliminar credenciales",
                command=_remove_creds,
                bg="#7F1D1D",
                fg="#FCA5A5",
                activebackground="#991B1B",
                activeforeground="#FFFFFF",
                font=("Segoe UI", 9),
                relief="flat",
                padx=10,
                pady=6,
                cursor="hand2",
            )
            btn_del.pack(side="left")

            btn_cancel = tk.Button(
                btn_box,
                text="Cerrar",
                command=dlg.destroy,
                bg="#1E2230",
                fg=TEXT_SECONDARY,
                activebackground="#2A3144",
                activeforeground=TEXT_PRIMARY,
                font=("Segoe UI", 9),
                relief="flat",
                padx=10,
                pady=6,
                cursor="hand2",
            )
            btn_cancel.pack(side="right")

            return dlg
        except Exception as exc:
            logger.error("Error construyendo diálogo de Spotify: %s", exc, exc_info=True)
            messagebox.showerror(
                "Error en Spotify API",
                f"No se pudo abrir la configuración de Spotify:\n{exc}",
                parent=self.root,
            )
            return None

    def _refresh_device_list(self) -> None:
        for item in self.device_tree.get_children():
            self.device_tree.delete(item)

        devices = self.device_store.list_devices()
        for dev in devices:
            ts = dev.get("registered_at_utc") or dev.get("registered_at", 0)
            time_str = time.strftime("%Y-%m-%d %H:%M", time.localtime(ts)) if ts else "Desconocida"
            self.device_tree.insert(
                "",
                "end",
                iid=dev["device_id"],
                values=(dev.get("label", "Móvil"), dev["device_id"], time_str),
            )

    def _revoke_selected_device(self) -> None:
        selected = self.device_tree.selection()
        if not selected:
            messagebox.showinfo("Selección requerida", "Por favor selecciona un dispositivo de la lista.")
            return

        device_id = selected[0]
        if messagebox.askyesno("Confirmar revocación", f"¿Revocar el acceso del dispositivo {device_id}?\nDeberá emparejarse nuevamente."):
            self.device_store.revoke_device(device_id)
            self._refresh_device_list()
            messagebox.showinfo("Dispositivo revocado", "El dispositivo ha sido revocado exitosamente.")

    def _on_keep_session_toggle(self) -> None:
        val = self.var_keep_session.get()
        self.config.keep_session_open = val
        logger.info("Opción 'keep_session_open' actualizada a %s", val)

    def _on_auto_start_toggle(self) -> None:
        val = self.var_auto_start.get()
        self.config.auto_start = val
        if val:
            ok = enable_autostart(minimized=True)
            if ok:
                logger.info("Auto-arranque de Windows habilitado correctamente.")
            else:
                logger.warning("No se pudo configurar completamente el auto-arranque.")
        else:
            disable_autostart()
            logger.info("Auto-arranque de Windows deshabilitado.")

    def _create_desktop_shortcut(self) -> None:
        try:
            lnk = create_desktop_shortcut()
            messagebox.showinfo(
                "Acceso Directo Creado",
                f"Se ha creado el acceso directo exitosamente en el Escritorio:\n\n{lnk}\n\nPuedes iniciar SecureDeck con permisos elevados haciendo doble clic en él.",
                parent=self.root,
            )
        except Exception as e:
            messagebox.showerror(
                "Error al Crear Acceso Directo",
                f"Ocurrió un error al crear el acceso directo:\n{e}",
                parent=self.root,
            )

    def _show_pin_dialog(self) -> None:
        dlg = tk.Toplevel(self.root)
        dlg.title("Configuración de PIN de Desbloqueo")
        dlg.geometry("380x280")
        dlg.configure(bg=CARD_BG)
        dlg.transient(self.root)
        dlg.grab_set()

        tk.Label(
            dlg,
            text="PIN de Windows Hello",
            font=("Segoe UI", 12, "bold"),
            fg=TEXT_PRIMARY,
            bg=CARD_BG,
        ).pack(anchor="w", padx=20, pady=(16, 4))

        tk.Label(
            dlg,
            text="Introduce el PIN que usas para iniciar sesión en tu PC.\nSe almacenará protegido con Windows DPAPI.",
            font=("Segoe UI", 9),
            fg=TEXT_SECONDARY,
            bg=CARD_BG,
            justify="left",
        ).pack(anchor="w", padx=20, pady=(0, 12))

        lbl_p1 = tk.Label(dlg, text="Nuevo PIN:", font=("Segoe UI", 9, "bold"), fg=TEXT_PRIMARY, bg=CARD_BG)
        lbl_p1.pack(anchor="w", padx=20, pady=(4, 2))
        entry_p1 = tk.Entry(dlg, show="•", font=("Segoe UI", 12), bg="#0F1117", fg=TEXT_PRIMARY, insertbackground=TEXT_PRIMARY)
        entry_p1.pack(fill="x", padx=20, pady=(0, 8))

        lbl_p2 = tk.Label(dlg, text="Confirmar PIN:", font=("Segoe UI", 9, "bold"), fg=TEXT_PRIMARY, bg=CARD_BG)
        lbl_p2.pack(anchor="w", padx=20, pady=(4, 2))
        entry_p2 = tk.Entry(dlg, show="•", font=("Segoe UI", 12), bg="#0F1117", fg=TEXT_PRIMARY, insertbackground=TEXT_PRIMARY)
        entry_p2.pack(fill="x", padx=20, pady=(0, 16))

        btn_box = tk.Frame(dlg, bg=CARD_BG)
        btn_box.pack(fill="x", padx=20, pady=(0, 16))

        def save_pin():
            p1 = entry_p1.get().strip()
            p2 = entry_p2.get().strip()
            if not p1:
                messagebox.showerror("Error", "El PIN no puede estar vacío.", parent=dlg)
                return
            if p1 != p2:
                messagebox.showerror("Error", "Los PINs no coinciden.", parent=dlg)
                return
            try:
                set_unlock_pin(p1)
                self._update_pin_status_label()
                messagebox.showinfo("PIN Guardado", "El PIN ha sido cifrado y configurado correctamente.", parent=dlg)
                dlg.destroy()
            except Exception as e:
                messagebox.showerror("Error", f"No se pudo guardar el PIN: {e}", parent=dlg)

        def remove_pin():
            if messagebox.askyesno("Eliminar PIN", "¿Deseas eliminar el PIN configurado?", parent=dlg):
                clear_unlock_pin()
                self._update_pin_status_label()
                messagebox.showinfo("PIN Eliminado", "El PIN ha sido eliminado.", parent=dlg)
                dlg.destroy()

        btn_save = tk.Button(btn_box, text="Guardar PIN", command=save_pin, bg=ACCENT_PRIMARY, fg="#FFFFFF", font=("Segoe UI", 9, "bold"), relief="flat", padx=12, pady=5)
        btn_save.pack(side="left")

        if has_unlock_pin():
            btn_del = tk.Button(btn_box, text="Eliminar", command=remove_pin, bg="#7F1D1D", fg="#FCA5A5", font=("Segoe UI", 9), relief="flat", padx=10, pady=5)
            btn_del.pack(side="left", padx=8)

        btn_cancel = tk.Button(btn_box, text="Cancelar", command=dlg.destroy, bg="#1E2230", fg=TEXT_SECONDARY, font=("Segoe UI", 9), relief="flat", padx=10, pady=5)
        btn_cancel.pack(side="right")

    def _show_pairing_qr_dialog(self) -> None:
        if not self.server_ip:
            detected = "127.0.0.1" if self.dev_mode else get_tailscale_ip()
            if detected:
                self.server_ip = detected
                self.lbl_endpoint.config(text=f"{self.server_ip}:{self.server_port}")
            else:
                messagebox.showwarning(
                    "Esperando a Tailscale",
                    "Aún no se ha detectado una IP de Tailscale (100.x.x.x).\n\n"
                    "Conecta Tailscale en Windows; el servidor arrancará automáticamente en unos segundos.",
                    parent=self.root,
                )
                return

        endpoint = f"{self.server_ip}:{self.server_port}"
        self.device_store.get_host_cert_fingerprint(
            san_ips=collect_host_san_ips([self.server_ip])
        )
        challenge = self.pairing_manager.create_pairing_challenge(
            tailscale_endpoint=endpoint,
            ttl_seconds=300,
        )
        qr_payload = self.pairing_manager.get_qr_payload()

        dlg = tk.Toplevel(self.root)
        dlg.title("Vincular Dispositivo Móvil")
        dlg.geometry("420x570")
        dlg.configure(bg=CARD_BG)
        dlg.transient(self.root)
        dlg.grab_set()

        tk.Label(
            dlg,
            text="Escanea este Código QR",
            font=("Segoe UI", 14, "bold"),
            fg=TEXT_PRIMARY,
            bg=CARD_BG,
        ).pack(pady=(16, 4))

        tk.Label(
            dlg,
            text="Abre SecureDeck en tu teléfono Android y escanea el código.\nVálido durante 5 minutos.",
            font=("Segoe UI", 9),
            fg=TEXT_SECONDARY,
            bg=CARD_BG,
            justify="center",
        ).pack(pady=(0, 12))

        # Generar imagen QR
        qr = qrcode.QRCode(box_size=7, border=2)
        qr.add_data(qr_payload)
        qr.make(fit=True)
        img = qr.make_image(fill_color="black", back_color="white")

        self._qr_image_ref = ImageTk.PhotoImage(img)
        qr_lbl = tk.Label(dlg, image=self._qr_image_ref, bg="white", padx=6, pady=6)
        qr_lbl.pack(pady=6)

        tk.Label(
            dlg,
            text=f"Endpoint TLS: https://{endpoint}",
            font=("Consolas", 10, "bold"),
            fg=COLOR_SUCCESS,
            bg=CARD_BG,
        ).pack(pady=(4, 2))

        if challenge.cert_fingerprint:
            tk.Label(
                dlg,
                text=f"SHA-256 Pin: {challenge.cert_fingerprint[:16]}...{challenge.cert_fingerprint[-8:]}",
                font=("Consolas", 8),
                fg=TEXT_SECONDARY,
                bg=CARD_BG,
            ).pack(pady=(0, 4))

        btn_close = tk.Button(
            dlg,
            text="Cerrar",
            command=dlg.destroy,
            bg=ACCENT_PRIMARY,
            fg="#FFFFFF",
            font=("Segoe UI", 10, "bold"),
            relief="flat",
            padx=16,
            pady=6,
        )
        btn_close.pack(pady=(12, 16))

    def _set_startup_error_visible(self, visible: bool, detail: str = "") -> None:
        """Muestra u oculta el banner de error y el botón 'Reintentar inicio'."""
        if not hasattr(self, "_startup_error_bar"):
            return
        try:
            if not self.root.winfo_exists():
                return
            is_packed = bool(self._startup_error_bar.winfo_manager())
            if visible:
                self.lbl_startup_error_detail.config(text=detail)
                if not is_packed:
                    self._startup_error_bar.pack(
                        fill="x",
                        padx=14,
                        pady=(0, 8),
                        before=self._btn_row,
                    )
            else:
                if is_packed:
                    self._startup_error_bar.pack_forget()
        except tk.TclError as exc:
            logger.debug("Widget Tkinter no disponible al actualizar banner de error: %s", exc)

    def _cancel_tailscale_retry(self) -> None:
        """Cancela cualquier temporizador pendiente de detección de Tailscale."""
        self._waiting_for_tailscale = False
        after_id = self._tailscale_retry_after_id
        self._tailscale_retry_after_id = None
        if after_id is not None:
            try:
                if self.root.winfo_exists():
                    self.root.after_cancel(after_id)
            except tk.TclError as exc:
                logger.debug("No se pudo cancelar timer de Tailscale: %s", exc)

    def _schedule_tailscale_retry(self) -> None:
        """Programa un sondeo no bloqueante de la interfaz Tailscale cada 3 segundos."""
        if self._is_closing or not self._waiting_for_tailscale or self.is_running:
            return
        if self._tailscale_retry_after_id is not None:
            return
        try:
            if self.root.winfo_exists():
                self._tailscale_retry_after_id = self.root.after(
                    self.TAILSCALE_RETRY_INTERVAL_MS,
                    self._probe_tailscale_async,
                )
        except tk.TclError as exc:
            logger.debug("No se pudo programar reintento de Tailscale: %s", exc)

    def _check_tailscale_probe_result(self) -> None:
        """Recolecta desde el hilo principal de Tkinter el resultado del sondeo de Tailscale."""
        self._tailscale_retry_after_id = None
        if self._is_closing or not self._waiting_for_tailscale or self.is_running:
            return
        result = self._tailscale_probe_result
        if result is None:
            try:
                if self.root.winfo_exists():
                    self._tailscale_retry_after_id = self.root.after(80, self._check_tailscale_probe_result)
            except tk.TclError as exc:
                logger.debug("No se pudo continuar sondeo de Tailscale: %s", exc)
            return

        self._tailscale_probe_result = None
        self._tailscale_probe_in_flight = False
        _, detected_ip = result
        if detected_ip:
            logger.info("Interfaz Tailscale disponible (%s); iniciando servidor TLS.", detected_ip)
            self.server_ip = detected_ip
            self._waiting_for_tailscale = False
            self._start_server()
        else:
            self._schedule_tailscale_retry()

    def _probe_tailscale_async(self) -> None:
        """Ejecuta get_tailscale_ip() en un hilo auxiliar sin tocar Tkinter desde hilos secundarios."""
        self._tailscale_retry_after_id = None
        if self._is_closing or not self._waiting_for_tailscale or self.is_running:
            return
        if self._tailscale_probe_in_flight:
            self._schedule_tailscale_retry()
            return

        self._tailscale_probe_in_flight = True
        self._tailscale_probe_result = None

        def _worker() -> None:
            detected_ip: Optional[str] = None
            try:
                detected_ip = get_tailscale_ip()
            except Exception as probe_err:
                logger.debug("Error sondeando interfaz Tailscale: %s", probe_err)
            finally:
                self._tailscale_probe_result = (True, detected_ip)

        threading.Thread(target=_worker, daemon=True, name="SecureDeck-TailscaleProbe").start()
        try:
            if not self._is_closing and self.root.winfo_exists():
                self._tailscale_retry_after_id = self.root.after(80, self._check_tailscale_probe_result)
        except tk.TclError as ui_err:
            self._tailscale_probe_in_flight = False
            logger.debug("GUI cerrada al iniciar sondeo de Tailscale: %s", ui_err)

    def _enter_waiting_for_tailscale(self, detail: str) -> None:
        """Deja el Host en estado de espera resiliente hasta que Tailscale asigne IP 100.x.x.x."""
        self._cancel_tailscale_retry()
        self.is_running = False
        self.server_ip = None
        self._startup_error = None
        self._waiting_for_tailscale = True
        self._set_startup_error_visible(False)

        if hasattr(self, "lbl_endpoint"):
            self.lbl_endpoint.config(text=f"Sin IP Tailscale (puerto {self.server_port})")
        if hasattr(self, "status_badge"):
            self.status_badge.config(text="● Esperando a Tailscale...", fg=COLOR_WARNING, bg="#231B0A")
        if hasattr(self, "lbl_tls_status"):
            self.lbl_tls_status.config(text="Esperando red Tailscale...", fg=COLOR_WARNING)
        if hasattr(self, "btn_toggle_server"):
            self.btn_toggle_server.config(text="Detener Espera", bg="#475569")

        logger.warning("%s Reintentando automáticamente cada %ds.", detail, self.TAILSCALE_RETRY_INTERVAL_MS // 1000)
        self._schedule_tailscale_retry()

    def _handle_startup_failure(self, exc: BaseException) -> None:
        """Clasifica el error real de arranque TLS/red, limpia claves temporales y habilita recuperación."""
        self._cancel_tailscale_retry()
        cleanup_uvicorn_ssl_key(self._tls_key_path)
        self._tls_key_path = None
        self.uvicorn_server = None
        self.is_running = False

        diag = classify_startup_error(exc, port=self.server_port)
        if diag.kind == StartupErrorKind.TAILSCALE_DISCONNECTED and not self.dev_mode:
            self._enter_waiting_for_tailscale(diag.detail)
            return

        self._startup_error = diag
        logger.error("Fallo al iniciar el servidor (%s): %s", diag.kind.value, diag.detail)

        if hasattr(self, "status_badge"):
            self.status_badge.config(text="● Error al Iniciar", fg=COLOR_DANGER, bg="#2A0B0B")
        if hasattr(self, "lbl_tls_status"):
            self.lbl_tls_status.config(text=diag.short_label, fg=COLOR_DANGER)
        if hasattr(self, "btn_toggle_server"):
            self.btn_toggle_server.config(text="Iniciar Servidor", bg=COLOR_SUCCESS)
        self._set_startup_error_visible(True, diag.detail)

    def _retry_server_start(self) -> None:
        """Relanza manualmente el arranque del servidor wss:// sin reiniciar toda la app."""
        self._set_startup_error_visible(False)
        self._startup_error = None
        self._cancel_tailscale_retry()
        if not self.dev_mode:
            self.server_ip = get_tailscale_ip()
        self._start_server()

    def _start_server(self) -> None:
        if self.is_running:
            return

        self._cancel_tailscale_retry()
        self._startup_error = None
        self._set_startup_error_visible(False)

        try:
            device_store = self.device_store
            bind_addr, cert_path, key_path, tls_fp = prepare_tls_server_startup(
                device_store=device_store,
                port=self.server_port,
                dev_mode=self.dev_mode,
                explicit_bind_ip=self.server_ip if self.dev_mode else None,
            )
            self.server_ip = bind_addr
            self._tls_key_path = key_path
            self._tls_fingerprint = tls_fp

            if hasattr(self, "lbl_endpoint"):
                self.lbl_endpoint.config(text=f"{bind_addr}:{self.server_port}")

            anti_replay = AntiReplayValidator(max_clock_skew_seconds=30, nonce_ttl_seconds=60)
            dispatcher = CommandDispatcher(device_store, anti_replay)
            rate_limiter = RateLimiter(max_rate_per_second=10.0, base_ban_duration_seconds=300.0)
            audit_logger = AuditLogger()

            app = create_app(
                dispatcher=dispatcher,
                device_store=device_store,
                pairing_manager=self.pairing_manager,
                rate_limiter=rate_limiter,
                audit_logger=audit_logger,
                allow_loopback=self.dev_mode,
            )

            cfg = uvicorn.Config(
                app=app,
                host=bind_addr,
                port=self.server_port,
                ssl_certfile=str(cert_path),
                ssl_keyfile=str(key_path),
                log_level="warning",
            )
            server_instance = uvicorn.Server(cfg)
            self.uvicorn_server = server_instance

            def run(active_server: uvicorn.Server = server_instance, active_key_path: Path = key_path) -> None:
                runtime_exc: Optional[BaseException] = None
                try:
                    active_server.run()
                except BaseException as ex:
                    if not isinstance(ex, SystemExit) or (ex.code not in (None, 0)):
                        runtime_exc = ex
                        logger.error("Error en el servidor ASGI uvicorn: %s", ex)
                finally:
                    cleanup_uvicorn_ssl_key(active_key_path)
                    if (
                        not self._is_closing
                        and not active_server.should_exit
                        and (runtime_exc is not None or not getattr(active_server, "started", False))
                    ):
                        err_obj = runtime_exc or RuntimeError(
                            f"El servidor TLS no pudo enlazarse en {bind_addr}:{self.server_port}"
                        )
                        try:
                            self.root.after(0, self._handle_startup_failure, err_obj)
                        except (tk.TclError, RuntimeError) as ui_err:
                            logger.debug("No se pudo notificar fallo de uvicorn a la GUI: %s", ui_err)

            self.server_thread = threading.Thread(target=run, daemon=True, name="SecureDeck-Uvicorn")
            self.server_thread.start()

            self.is_running = True
            self.status_badge.config(text="● Servidor TLS Activo", fg=COLOR_SUCCESS, bg="#062817")
            self.lbl_tls_status.config(
                text=f"TLS Activo (WSS • SHA-256: {tls_fp[:12]}...)",
                fg=COLOR_SUCCESS,
            )
            self.btn_toggle_server.config(text="Detener Servidor", bg=COLOR_DANGER)
            logger.info(
                "Servidor TLS iniciado en segundo plano en https://%s:%s (SHA-256: %s...)",
                bind_addr,
                self.server_port,
                tls_fp[:16],
            )

        except TailscaleUnavailableError as ts_err:
            self._enter_waiting_for_tailscale(str(ts_err))
        except Exception as e:
            self._handle_startup_failure(e)

    def _stop_server(self) -> None:
        was_waiting = self._waiting_for_tailscale
        self._cancel_tailscale_retry()
        self._startup_error = None
        self._set_startup_error_visible(False)

        if not self.is_running or not self.uvicorn_server:
            cleanup_uvicorn_ssl_key(self._tls_key_path)
            self._tls_key_path = None
            if was_waiting:
                self.status_badge.config(text="● Servidor Detenido", fg=COLOR_WARNING, bg="#231B0A")
                if hasattr(self, "lbl_tls_status"):
                    self.lbl_tls_status.config(text="TLS en espera (Servidor detenido)", fg=COLOR_WARNING)
                self.btn_toggle_server.config(text="Iniciar Servidor", bg=COLOR_SUCCESS)
            return

        self.uvicorn_server.should_exit = True
        if self.server_thread and self.server_thread.is_alive():
            self.server_thread.join(timeout=1.5)
        cleanup_uvicorn_ssl_key(self._tls_key_path)
        self._tls_key_path = None
        self.is_running = False
        self.status_badge.config(text="● Servidor Detenido", fg=COLOR_WARNING, bg="#231B0A")
        if hasattr(self, "lbl_tls_status"):
            self.lbl_tls_status.config(text="TLS en espera (Servidor detenido)", fg=COLOR_WARNING)
        self.btn_toggle_server.config(text="Iniciar Servidor", bg=COLOR_SUCCESS)
        logger.info("Servidor detenido por el usuario.")

    def _toggle_server(self) -> None:
        if self.is_running or self._waiting_for_tailscale:
            self._stop_server()
        else:
            self._start_server()

    def _on_close(self) -> None:
        self._is_closing = True
        self._cancel_tailscale_retry()
        disconnect_discord_rpc()
        release_audio_stream()
        self._stop_server()
        self.root.destroy()

    def _on_update_server_clicked(self) -> None:
        """Lanza la verificación y actualización resiliente del servidor (Git auto-reparable o ZIP HTTPS)."""
        def update_progress(msg: str) -> None:
            try:
                self.root.after(0, lambda m=msg: self.btn_update.config(text=m[:22]))
            except Exception as _exc:

                logger.debug("Excepción controlada en gui: %s", type(_exc).__name__)

        def run_update():
            repo_root = Path(__file__).resolve().parent.parent.parent
            try:
                self.root.after(0, lambda: self.btn_update.config(state="disabled", text="Comprobando..."))

                res = perform_resilient_update(
                    repo_root=repo_root,
                    progress_callback=update_progress,
                    install_dependencies=True,
                )

                if not res.get("updated"):
                    self.root.after(
                        0,
                        lambda m=res.get("message", "El servidor ya está en la última versión."): messagebox.showinfo(
                            "Actualización",
                            m,
                            parent=self.root,
                        ),
                    )
                    return

                def restart():
                    messagebox.showinfo(
                        "Actualización Exitosa",
                        f"{res.get('message', 'El servidor ha sido actualizado exitosamente.')}\n\n"
                        "La aplicación se reiniciará ahora.",
                        parent=self.root,
                    )
                    self._stop_server()
                    subprocess.Popen(build_host_restart_command(repo_root), cwd=str(repo_root))
                    self.root.destroy()

                self.root.after(0, restart)

            except Exception as e:
                logger.error("Error durante la actualización del servidor: %s", e)
                self.root.after(
                    0,
                    lambda err=str(e): messagebox.showerror(
                        "Error de Actualización",
                        f"Ocurrió un error al actualizar el servidor:\n{err}",
                        parent=self.root,
                    ),
                )
            finally:
                self.root.after(0, lambda: self.btn_update.config(state="normal", text="Actualizar Servidor"))

        threading.Thread(target=run_update, daemon=True).start()

    def _relaunch_admin(self) -> None:
        """Solicita elevación UAC y relanza la GUI con permisos de Administrador."""
        if messagebox.askyesno(
            "Elevar Privilegios UAC",
            "¿Deseas reiniciar RemoteControler Host con permisos de Administrador?\n\n"
            "Esto activa el desbloqueo real de Windows en Winlogon (tscon) y control total de procesos.",
            parent=self.root,
        ):
            self._stop_server()
            if relaunch_as_admin():
                self.root.destroy()
            else:
                messagebox.showerror(
                    "Error de Elevación",
                    "No se pudo elevar a Administrador. Verifica los permisos de usuario de Windows.",
                    parent=self.root,
                )
                self._start_server()



def launch_gui(minimized: bool = False, dev_mode: bool = False) -> None:
    """Punto de entrada para ejecutar la interfaz gráfica de usuario de RemoteControler."""
    root = tk.Tk()
    app = HostDashboardApp(root, minimized=minimized, dev_mode=dev_mode)
    root.mainloop()


if __name__ == "__main__":
    launch_gui()
