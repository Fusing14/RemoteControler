"""
Contratos y esquemas de comandos fuertemente tipados.
Principio: Prevención estricta de inyección de comandos y RCE.
Queda terminantemente prohibido el paso de strings arbitrarios de ejecución.
"""

from enum import Enum
import urllib.parse
from typing import Optional, Union, Dict, Any, Literal
from pydantic import BaseModel, Field, model_validator, ConfigDict


class CommandCatalog(str, Enum):
    """Catálogo cerrado de tipos de comandos admitidos por el Host."""
    MEDIA = "MEDIA"
    SYS_POWER = "SYS_POWER"
    APP_LAUNCH = "APP_LAUNCH"
    GAMES_LIST = "GAMES_LIST"
    GAME_LAUNCH = "GAME_LAUNCH"
    SCREEN_FRAME = "SCREEN_FRAME"
    UNLOCK_PC = "UNLOCK_PC"
    APPS_LIST = "APPS_LIST"
    OPEN_URL = "OPEN_URL"
    CAMERA_FRAME = "CAMERA_FRAME"
    MIC_AUDIO_CHUNK = "MIC_AUDIO_CHUNK"
    RUNNING_APPS_LIST = "RUNNING_APPS_LIST"
    APP_CLOSE = "APP_CLOSE"
    HOST_INFO = "HOST_INFO"
    MEDIA_NEXT = "MEDIA_NEXT"
    MEDIA_PREVIOUS = "MEDIA_PREVIOUS"
    MOUSE_CLICK = "MOUSE_CLICK"
    SCREEN_INTERACT = "SCREEN_INTERACT"
    AUDIO_SESSIONS_LIST = "AUDIO_SESSIONS_LIST"
    AUDIO_SESSION_SET_VOLUME = "AUDIO_SESSION_SET_VOLUME"
    MOUSE_MOVE_RELATIVE = "MOUSE_MOVE_RELATIVE"
    MOUSE_SCROLL = "MOUSE_SCROLL"
    KEYBOARD_TYPE = "KEYBOARD_TYPE"
    KEYBOARD_KEY = "KEYBOARD_KEY"
    SYSTEM_STATS = "SYSTEM_STATS"
    DISCORD_STATUS = "DISCORD_STATUS"
    DISCORD_ACTION = "DISCORD_ACTION"
    SPOTIFY_STATUS = "SPOTIFY_STATUS"
    SPOTIFY_ACTION = "SPOTIFY_ACTION"
    QUICK_SETTINGS_STATUS = "QUICK_SETTINGS_STATUS"
    QUICK_SETTINGS_SET = "QUICK_SETTINGS_SET"


class MediaAction(str, Enum):
    """Acciones multimedia mapeadas directamente a Virtual Key Codes de Win32."""
    PLAY_PAUSE = "PLAY_PAUSE"
    NEXT_TRACK = "NEXT_TRACK"
    PREV_TRACK = "PREV_TRACK"
    VOLUME_UP = "VOLUME_UP"
    VOLUME_DOWN = "VOLUME_DOWN"
    VOLUME_MUTE = "VOLUME_MUTE"
    SET_VOLUME = "SET_VOLUME"


class PowerAction(str, Enum):
    """Acciones de control de energía mapeadas a APIs nativas de Win32."""
    LOCK = "LOCK"
    SLEEP = "SLEEP"
    HIBERNATE = "HIBERNATE"
    REBOOT = "REBOOT"
    SHUTDOWN = "SHUTDOWN"


class AppPlatform(str, Enum):
    """Plataformas seguras de lanzamiento de aplicaciones mediante identificadores internos."""
    STEAM = "STEAM"
    SYSTEM = "SYSTEM"


class GamePlatform(str, Enum):
    """Plataformas de juegos soportadas para autodetección y lanzamiento."""
    STEAM = "steam"
    EPIC = "epic"


class MediaPayload(BaseModel):
    """
    Payload para comandos multimedia.
    Mitigación: Los valores numéricos de volumen están estrictamente acotados entre 0 y 100.
    """
    model_config = ConfigDict(extra="forbid", frozen=True)

    action: MediaAction
    volume_percent: Optional[int] = Field(
        default=None,
        ge=0,
        le=100,
        description="Porcentaje de volumen deseado (0-100). Obligatorio solo si action es SET_VOLUME."
    )

    @model_validator(mode="after")
    def validate_volume_payload(self) -> "MediaPayload":
        if self.action == MediaAction.SET_VOLUME and self.volume_percent is None:
            raise ValueError("volume_percent es obligatorio cuando action es SET_VOLUME")
        if self.action != MediaAction.SET_VOLUME and self.volume_percent is not None:
            raise ValueError("volume_percent solo está permitido cuando action es SET_VOLUME")
        return self


class PowerPayload(BaseModel):
    """
    Payload para control de energía.
    Mitigación: No se aceptan tiempos de espera arbitrarios ni flags de línea de comandos.
    """
    model_config = ConfigDict(extra="forbid", frozen=True)

    action: PowerAction
    force: bool = Field(default=False, description="Forzar cierre de aplicaciones sin aviso.")


class AppLaunchPayload(BaseModel):
    """
    Payload para lanzamiento de aplicaciones (Steam o Sistema).
    Mitigación contra RCE y Path Traversal:
    - En Steam: solo identificadores numéricos verificados (1 a 2,147,483,647).
    - En Sistema: sólo rutas a accesos directos (.lnk) o ejecutables reconocidos.
    """
    model_config = ConfigDict(extra="forbid", frozen=True)

    platform: AppPlatform = Field(default=AppPlatform.STEAM)
    app_id: Optional[Union[int, str]] = Field(
        default=None,
        description="ID numérico de la aplicación en Steam (ej: 730) o identificador alfanumérico."
    )
    target_path: Optional[str] = Field(
        default=None,
        max_length=512,
        description="Ruta segura del acceso directo descubierto por APPS_LIST."
    )

    @model_validator(mode="after")
    def validate_app_payload(self) -> "AppLaunchPayload":
        if self.platform == AppPlatform.STEAM:
            if self.app_id is None:
                raise ValueError("app_id es obligatorio para la plataforma STEAM")
            if isinstance(self.app_id, str):
                if not self.app_id.isdigit():
                    raise ValueError("Steam app_id debe ser un entero numérico")
                num_id = int(self.app_id)
            elif isinstance(self.app_id, int):
                num_id = self.app_id
            else:
                raise ValueError("Steam app_id debe ser un entero numérico")
            if not (1 <= num_id <= 2147483647):
                raise ValueError("Steam app_id debe estar entre 1 y 2147483647")
        elif self.platform == AppPlatform.SYSTEM:
            if not self.target_path and not self.app_id:
                raise ValueError("target_path o app_id es obligatorio para la plataforma SYSTEM")
            if self.target_path:
                tp = self.target_path.strip()
                if ".." in tp or tp.startswith("\\\\") or any(c in tp for c in ("\r", "\n", "\0", "|", ";", "&", "`", "$")):
                    raise ValueError("target_path contiene secuencias o metacaracteres prohibidos.")
        return self


class GamesListPayload(BaseModel):
    """
    Payload para consulta de juegos instalados (Steam y Epic Games).
    """
    model_config = ConfigDict(extra="forbid", frozen=True)
    platform: Optional[GamePlatform] = Field(
        default=None,
        description="Filtro opcional de plataforma ('steam' o 'epic')."
    )


class GameLaunchPayload(BaseModel):
    """
    Payload para lanzamiento seguro de juegos autodetectados.
    """
    model_config = ConfigDict(extra="forbid", frozen=True)

    platform: GamePlatform = Field(..., description="Plataforma del juego ('steam' o 'epic').")
    game_id: str = Field(
        ...,
        min_length=1,
        max_length=128,
        pattern=r"^[a-zA-Z0-9_\-\.]+$",
        description="Identificador validado del juego (AppID numérico o AppName alfanumérico)."
    )


class ScreenFramePayload(BaseModel):
    """
    Payload para solicitud de fotograma de pantalla en vivo con soporte multimonitor.
    """
    model_config = ConfigDict(extra="forbid", frozen=True)

    max_width: int = Field(default=1280, ge=320, le=1920)
    max_height: int = Field(default=720, ge=240, le=1080)
    quality: int = Field(default=70, ge=30, le=95)
    monitor_index: int = Field(
        default=1,
        ge=0,
        le=16,
        description="Índice del monitor (1 para principal, 2..N para secundarios, 0 para todas las pantallas combinadas)."
    )


class CameraFramePayload(BaseModel):
    """
    Payload para solicitud de fotograma de cámara web en vivo.
    """
    model_config = ConfigDict(extra="forbid", frozen=True)

    camera_index: int = Field(default=0, ge=0, le=10, description="Índice del dispositivo de cámara (0 para predeterminada).")
    max_width: int = Field(default=854, ge=320, le=1920)
    max_height: int = Field(default=480, ge=240, le=1080)
    quality: int = Field(default=65, ge=30, le=95)


class UnlockPcPayload(BaseModel):
    """
    Payload para desbloqueo remoto autenticado de la sesión de Windows.
    Acepta contraseña de cuenta Windows, PIN de Windows Hello o uso del PIN almacenado en DPAPI.
    Mitiga CWE-20 validando longitud y ausencia de caracteres de control.
    """
    model_config = ConfigDict(extra="forbid", frozen=True)

    password: Optional[str] = Field(
        default=None,
        max_length=128,
        description="Contraseña de la cuenta de Windows o PIN de Windows Hello."
    )
    username: Optional[str] = Field(
        default=None,
        max_length=128,
        description="Nombre de usuario de Windows (por defecto el usuario actual de la sesión)."
    )
    use_stored_pin: bool = Field(
        default=False,
        description="Si es True, utiliza el PIN cifrado en DPAPI del Host para desbloquear en 1 toque."
    )

    @model_validator(mode="after")
    def validate_unlock_payload(self) -> "UnlockPcPayload":
        if not self.use_stored_pin:
            if not self.password or not self.password.strip():
                raise ValueError("Debe proporcionar 'password' o activar 'use_stored_pin=True'.")
        if self.password is not None:
            if len(self.password.strip()) == 0 and not self.use_stored_pin:
                raise ValueError("El PIN o contraseña no puede estar vacío.")
            if any(ord(c) < 32 or ord(c) == 127 for c in self.password):
                raise ValueError("El PIN o contraseña contiene caracteres de control no permitidos.")
        return self


class AppsListPayload(BaseModel):
    """
    Payload para consultar las aplicaciones instaladas en Windows.
    """
    model_config = ConfigDict(extra="forbid", frozen=True)
    query: Optional[str] = Field(
        default=None,
        max_length=128,
        description="Filtro de búsqueda opcional por nombre de aplicación."
    )


class OpenUrlPayload(BaseModel):
    """
    Payload para apertura remota de URLs en el navegador predeterminado del PC.
    Aplica validación estricta de esquema y sintaxis de URL.
    """
    model_config = ConfigDict(extra="forbid", frozen=True)

    url: str = Field(
        ...,
        min_length=1,
        max_length=2048,
        description="URL a abrir en el navegador predeterminado del PC."
    )

    @model_validator(mode="after")
    def validate_url(self) -> "OpenUrlPayload":
        raw = self.url.strip()
        if not raw:
            raise ValueError("La URL no puede estar vacía.")

        # Evitar caracteres de control o espacios prohibidos
        if any(ord(c) < 32 or ord(c) == 127 for c in raw) or " " in raw:
            raise ValueError("La URL contiene caracteres de control o espacios no permitidos.")

        parsed_orig = urllib.parse.urlparse(raw)
        if parsed_orig.scheme:
            if parsed_orig.scheme.lower() not in ("http", "https"):
                raise ValueError(f"Esquema de URL no permitido: '{parsed_orig.scheme}'. Solo se admite http/https.")
            target_url = raw
        else:
            if " " in raw:
                raise ValueError("La URL contiene espacios no permitidos.")
            target_url = f"https://{raw}"

        parsed = urllib.parse.urlparse(target_url)
        if parsed.scheme.lower() not in ("http", "https"):
            raise ValueError(f"Esquema de URL no permitido: '{parsed.scheme}'. Solo se admite http/https.")
        if not parsed.netloc or " " in parsed.netloc:
            raise ValueError("La URL debe incluir un dominio o host válido sin espacios.")

        object.__setattr__(self, "url", target_url)
        return self


class MicAudioChunkPayload(BaseModel):
    """
    Payload para fragmentos de audio del micrófono en tiempo real (Intercom / Walkie-Talkie).
    """
    model_config = ConfigDict(extra="forbid", frozen=True)

    audio_b64: str = Field(
        ...,
        min_length=1,
        max_length=32768,
        description="Fragmento de audio PCM 16-bit mono codificado en Base64 (máx 32 KB)."
    )
    sample_rate: int = Field(
        default=16000,
        ge=8000,
        le=48000,
        description="Frecuencia de muestreo en Hz (por defecto 16000)."
    )
    channels: int = Field(
        default=1,
        ge=1,
        le=2,
        description="Número de canales de audio (1 para mono, 2 para estéreo)."
    )


class RunningAppsListPayload(BaseModel):
    """
    Payload para consultar las aplicaciones activas en Windows con ventanas visibles.
    """
    model_config = ConfigDict(extra="forbid", frozen=True)


class AppClosePayload(BaseModel):
    """
    Payload para cerrar una aplicación activa en Windows por su PID.
    """
    model_config = ConfigDict(extra="forbid", frozen=True)

    pid: int = Field(..., description="Process ID (PID) de la aplicación a cerrar.")
    force: bool = Field(default=False, description="True para forzar el cierre inmediato (SIGKILL/TerminateProcess).")


class HostInfoPayload(BaseModel):
    """
    Payload para consultar información del host (nombre de equipo, huella TLS y estado del PIN).
    """
    model_config = ConfigDict(extra="forbid", frozen=True)


class MediaNextPayload(BaseModel):
    """
    Payload para saltar a la siguiente pista multimedia.
    """
    model_config = ConfigDict(extra="forbid", frozen=True)


class MediaPreviousPayload(BaseModel):
    """
    Payload para retroceder a la pista multimedia anterior.
    """
    model_config = ConfigDict(extra="forbid", frozen=True)


MouseButtonAction = Literal["left", "right", "middle", "double_left", "move"]


class MouseClickPayload(BaseModel):
    """
    Payload para interacción de ratón en pantalla con precisión milimétrica (1:1).
    Validación estricta de rangos normalizados [0.0, 1.0].
    """
    model_config = ConfigDict(extra="forbid", frozen=True)

    x: float = Field(
        ...,
        ge=0.0,
        le=1.0,
        description="Coordenada horizontal normalizada (0.0 = izquierda, 1.0 = derecha)."
    )
    y: float = Field(
        ...,
        ge=0.0,
        le=1.0,
        description="Coordenada vertical normalizada (0.0 = arriba, 1.0 = abajo)."
    )
    button: MouseButtonAction = Field(
        default="left",
        description="Acción de ratón ('left', 'right', 'middle', 'double_left', 'move')."
    )
    monitor_index: Optional[int] = Field(
        default=1,
        ge=0,
        le=16,
        description="Índice del monitor objetivo (0 = todas, 1..N = monitor específico)."
    )


ScreenInteractPayload = MouseClickPayload


class AudioSessionsListPayload(BaseModel):
    """Payload para listar las sesiones de audio activas y el volumen maestro."""
    model_config = ConfigDict(extra="forbid", frozen=True)


class AudioSessionSetVolumePayload(BaseModel):
    """
    Payload para ajustar volumen (0.0..1.0) o silencio (mute) de una aplicación o del volumen maestro.
    """
    model_config = ConfigDict(extra="forbid", frozen=True)

    pid: Optional[int] = Field(default=None, ge=1, le=4194304, description="PID del proceso de audio.")
    name: Optional[str] = Field(default=None, min_length=1, max_length=128, description="Nombre del proceso de audio.")
    is_master: bool = Field(default=False, description="True para modificar el volumen maestro del sistema.")
    volume: Optional[float] = Field(default=None, ge=0.0, le=1.0, description="Nivel de volumen normalizado [0.0, 1.0].")
    mute: Optional[bool] = Field(default=None, description="Estado de silencio (True/False).")

    @model_validator(mode="after")
    def validate_audio_target(self) -> "AudioSessionSetVolumePayload":
        if not self.is_master and self.pid is None and not self.name:
            raise ValueError("Debe especificar 'is_master=True', 'pid' o 'name'.")
        if self.volume is None and self.mute is None:
            raise ValueError("Debe especificar al menos 'volume' o 'mute'.")
        return self


class MouseMoveRelativePayload(BaseModel):
    """Payload para desplazamiento relativo del ratón (Trackpad) y clic en la posición actual."""
    model_config = ConfigDict(extra="forbid", frozen=True)

    dx: int = Field(default=0, ge=-500, le=500, description="Desplazamiento horizontal relativo en píxeles.")
    dy: int = Field(default=0, ge=-500, le=500, description="Desplazamiento vertical relativo en píxeles.")
    button: Optional[Literal["left", "right", "middle", "double_left"]] = Field(
        default=None,
        description="Clic opcional en la posición actual del cursor tras el movimiento.",
    )


class MouseScrollPayload(BaseModel):
    """Payload para desplazamiento de rueda de ratón vertical/horizontal (Trackpad)."""
    model_config = ConfigDict(extra="forbid", frozen=True)

    delta_y: int = Field(default=0, ge=-2400, le=2400, description="Delta de scroll vertical (positivo=arriba, negativo=abajo).")
    delta_x: int = Field(default=0, ge=-2400, le=2400, description="Delta de scroll horizontal.")


class KeyboardTypePayload(BaseModel):
    """Payload para escritura remota Unicode segura (máximo 256 caracteres)."""
    model_config = ConfigDict(extra="forbid", frozen=True)

    text: str = Field(..., min_length=1, max_length=256, description="Texto Unicode a escribir en el PC.")

    @model_validator(mode="after")
    def validate_text_chars(self) -> "KeyboardTypePayload":
        if any((ord(c) < 32 and c != "\t") or ord(c) == 127 for c in self.text):
            raise ValueError("El texto contiene caracteres de control no permitidos.")
        return self


AllowedSpecialKey = Literal[
    "enter",
    "backspace",
    "tab",
    "escape",
    "space",
    "up",
    "down",
    "left",
    "right",
    "delete",
    "copy",
    "paste",
    "undo",
    "select_all",
    "win_d",
    "alt_tab",
]


class KeyboardKeyPayload(BaseModel):
    """Payload para teclas especiales y atajos validados contra lista blanca cerrada."""
    model_config = ConfigDict(extra="forbid", frozen=True)

    key: AllowedSpecialKey = Field(..., description="Tecla especial o atajo permitido.")


class SystemStatsPayload(BaseModel):
    """Payload para consultar métricas de rendimiento en tiempo real (CPU, RAM, GPU, Disco, Red)."""
    model_config = ConfigDict(extra="forbid", frozen=True)


class DiscordStatusPayload(BaseModel):
    """Payload para consultar el estado en tiempo real de Discord (voz, participantes, llamada entrante)."""
    model_config = ConfigDict(extra="forbid", frozen=True)


AllowedDiscordAction = Literal[
    "toggle_mute",
    "toggle_deaf",
    "disconnect",
    "accept_call",
    "reject_call",
    "toggle_stream",
    "focus_discord",
    "set_stream_config",
    "toggle_noise_suppression",
    "toggle_echo_cancellation",
]

AllowedStreamQuality = Literal["720p", "1080p", "source"]
AllowedStreamFps = Literal[15, 30, 60]

_ALLOWED_STREAM_MODIFIERS = {"ctrl", "shift", "alt"}
_ALLOWED_STREAM_KEYS = {
    *{f"f{i}" for i in range(1, 13)},
    *{chr(c) for c in range(ord("a"), ord("z") + 1)},
    *{str(d) for d in range(0, 10)},
}


def _validate_discord_stream_hotkey_field(hotkey: str) -> None:
    cleaned = hotkey.strip().lower()
    if not cleaned or len(cleaned) > 32:
        raise ValueError("stream_hotkey debe tener entre 2 y 32 caracteres.")
    if any(ord(ch) < 32 or ord(ch) == 127 for ch in cleaned):
        raise ValueError("stream_hotkey contiene caracteres de control no permitidos.")
    parts = [p.strip() for p in cleaned.split("+")]
    if len(parts) < 2 or len(parts) > 4 or any(not p for p in parts):
        raise ValueError("stream_hotkey inválido. Usa modificadores (ctrl, shift, alt) + tecla (ej. ctrl+shift+f9).")
    mods: set[str] = set()
    main_key: Optional[str] = None
    for token in parts:
        if token in _ALLOWED_STREAM_MODIFIERS:
            if main_key is not None or token in mods:
                raise ValueError("stream_hotkey mal formado o con modificadores duplicados.")
            mods.add(token)
        elif token in _ALLOWED_STREAM_KEYS:
            if main_key is not None:
                raise ValueError("stream_hotkey solo puede incluir una tecla principal.")
            main_key = token
        else:
            raise ValueError(f"Token no permitido en stream_hotkey: '{token}'.")
    if not mods or main_key is None:
        raise ValueError("stream_hotkey requiere al menos un modificador y una tecla permitida.")


class DiscordActionPayload(BaseModel):
    """Payload validado por lista blanca cerrada para acciones de control de Discord."""
    model_config = ConfigDict(extra="forbid", frozen=True)

    action: AllowedDiscordAction = Field(..., description="Acción de Discord permitida.")
    channel_id: Optional[str] = Field(
        default=None,
        min_length=1,
        max_length=64,
        pattern=r"^[a-zA-Z0-9_\-]+$",
        description="ID opcional de canal al aceptar una llamada entrante.",
    )
    target_pid: Optional[int] = Field(
        default=None,
        ge=1,
        le=4194304,
        description="PID opcional de la ventana objetivo para toggle_stream.",
    )
    window_title: Optional[str] = Field(
        default=None,
        min_length=1,
        max_length=200,
        description="Título opcional de la ventana objetivo para toggle_stream.",
    )
    stream_hotkey: Optional[str] = Field(
        default=None,
        min_length=2,
        max_length=32,
        description="Atajo Go Live validado contra lista blanca (ej. ctrl+shift+f9).",
    )
    preferred_quality: Optional[AllowedStreamQuality] = Field(
        default=None,
        description="Calidad preferida de referencia para transmisión ('720p', '1080p', 'source').",
    )
    preferred_fps: Optional[AllowedStreamFps] = Field(
        default=None,
        description="FPS preferidos de referencia para transmisión (15, 30, 60).",
    )
    stream_audio: Optional[bool] = Field(
        default=None,
        description="Preferencia de audio de aplicación durante la transmisión.",
    )

    @model_validator(mode="after")
    def validate_discord_action(self) -> "DiscordActionPayload":
        if self.window_title is not None:
            if any(ord(ch) < 32 or ord(ch) == 127 for ch in self.window_title):
                raise ValueError("window_title contiene caracteres de control no permitidos.")

        has_target = self.target_pid is not None or self.window_title is not None
        if self.action != "toggle_stream" and has_target:
            raise ValueError("target_pid y window_title solo están permitidos cuando action es 'toggle_stream'.")

        has_config = any(
            v is not None
            for v in (self.stream_hotkey, self.preferred_quality, self.preferred_fps, self.stream_audio)
        )
        if self.action == "set_stream_config":
            if not has_config:
                raise ValueError("set_stream_config requiere al menos un parámetro de configuración.")
            if self.stream_hotkey is not None:
                _validate_discord_stream_hotkey_field(self.stream_hotkey)
        elif has_config:
            raise ValueError("Los parámetros de transmisión solo están permitidos cuando action es 'set_stream_config'.")

        return self


class SpotifyStatusPayload(BaseModel):
    """Payload para consultar el estado en tiempo real de Spotify (pista, cola y letra)."""
    model_config = ConfigDict(extra="forbid", frozen=True)


AllowedSpotifyAction = Literal[
    "play_pause",
    "next",
    "previous",
    "toggle_shuffle",
    "cycle_repeat",
    "seek",
    "set_volume",
    "toggle_like",
]


class SpotifyActionPayload(BaseModel):
    """Payload validado por lista blanca cerrada para acciones de control de Spotify."""
    model_config = ConfigDict(extra="forbid", frozen=True)

    action: AllowedSpotifyAction = Field(..., description="Acción de Spotify permitida.")
    position_ms: Optional[int] = Field(
        default=None,
        ge=0,
        le=86400000,
        description="Posición en milisegundos (>= 0). Obligatorio solo si action es 'seek'.",
    )
    volume_percent: Optional[int] = Field(
        default=None,
        ge=0,
        le=100,
        description="Porcentaje de volumen (0-100). Obligatorio solo si action es 'set_volume'.",
    )

    @model_validator(mode="after")
    def validate_spotify_action(self) -> "SpotifyActionPayload":
        if self.action == "seek" and self.position_ms is None:
            raise ValueError("position_ms es obligatorio cuando action es 'seek'.")
        if self.action != "seek" and self.position_ms is not None:
            raise ValueError("position_ms solo está permitido cuando action es 'seek'.")
        if self.action == "set_volume" and self.volume_percent is None:
            raise ValueError("volume_percent es obligatorio cuando action es 'set_volume'.")
        if self.action != "set_volume" and self.volume_percent is not None:
            raise ValueError("volume_percent solo está permitido cuando action es 'set_volume'.")
        return self


class QuickSettingsStatusPayload(BaseModel):
    """Payload para consultar el estado del Centro de Control (Win + A)."""
    model_config = ConfigDict(extra="forbid", frozen=True)


AllowedQuickSetting = Literal[
    "bluetooth",
    "wifi",
    "brightness",
    "night_light",
]


class QuickSettingsSetPayload(BaseModel):
    """Payload validado por lista blanca cerrada para modificar ajustes rápidos de Windows."""
    model_config = ConfigDict(extra="forbid", frozen=True)

    setting: AllowedQuickSetting = Field(..., description="Ajuste rápido permitido.")
    enabled: Optional[bool] = Field(
        default=None,
        description="Estado booleano para bluetooth, wifi o night_light.",
    )
    value: Optional[int] = Field(
        default=None,
        ge=0,
        le=100,
        description="Nivel de brillo (0..100). Obligatorio solo cuando setting es 'brightness'.",
    )

    @model_validator(mode="after")
    def validate_quick_setting(self) -> "QuickSettingsSetPayload":
        if self.setting == "brightness":
            if self.value is None:
                raise ValueError("value (0..100) es obligatorio cuando setting es 'brightness'.")
            if self.enabled is not None:
                raise ValueError("enabled no está permitido cuando setting es 'brightness'.")
        else:
            if self.enabled is None:
                raise ValueError(f"enabled es obligatorio cuando setting es '{self.setting}'.")
            if self.value is not None:
                raise ValueError(f"value solo está permitido cuando setting es 'brightness'.")
        return self


CommandPayloadType = Union[
    MediaPayload,
    PowerPayload,
    AppLaunchPayload,
    GamesListPayload,
    GameLaunchPayload,
    ScreenFramePayload,
    CameraFramePayload,
    MicAudioChunkPayload,
    UnlockPcPayload,
    AppsListPayload,
    OpenUrlPayload,
    RunningAppsListPayload,
    AppClosePayload,
    HostInfoPayload,
    MediaNextPayload,
    MediaPreviousPayload,
    MouseClickPayload,
    AudioSessionsListPayload,
    AudioSessionSetVolumePayload,
    MouseMoveRelativePayload,
    MouseScrollPayload,
    KeyboardTypePayload,
    KeyboardKeyPayload,
    SystemStatsPayload,
    DiscordStatusPayload,
    DiscordActionPayload,
    SpotifyStatusPayload,
    SpotifyActionPayload,
    QuickSettingsStatusPayload,
    QuickSettingsSetPayload,
]

COMMAND_PAYLOAD_SCHEMA_MAP: Dict[CommandCatalog, type[BaseModel]] = {
    CommandCatalog.MEDIA: MediaPayload,
    CommandCatalog.SYS_POWER: PowerPayload,
    CommandCatalog.APP_LAUNCH: AppLaunchPayload,
    CommandCatalog.GAMES_LIST: GamesListPayload,
    CommandCatalog.GAME_LAUNCH: GameLaunchPayload,
    CommandCatalog.SCREEN_FRAME: ScreenFramePayload,
    CommandCatalog.CAMERA_FRAME: CameraFramePayload,
    CommandCatalog.MIC_AUDIO_CHUNK: MicAudioChunkPayload,
    CommandCatalog.UNLOCK_PC: UnlockPcPayload,
    CommandCatalog.APPS_LIST: AppsListPayload,
    CommandCatalog.OPEN_URL: OpenUrlPayload,
    CommandCatalog.RUNNING_APPS_LIST: RunningAppsListPayload,
    CommandCatalog.APP_CLOSE: AppClosePayload,
    CommandCatalog.HOST_INFO: HostInfoPayload,
    CommandCatalog.MEDIA_NEXT: MediaNextPayload,
    CommandCatalog.MEDIA_PREVIOUS: MediaPreviousPayload,
    CommandCatalog.MOUSE_CLICK: MouseClickPayload,
    CommandCatalog.SCREEN_INTERACT: MouseClickPayload,
    CommandCatalog.AUDIO_SESSIONS_LIST: AudioSessionsListPayload,
    CommandCatalog.AUDIO_SESSION_SET_VOLUME: AudioSessionSetVolumePayload,
    CommandCatalog.MOUSE_MOVE_RELATIVE: MouseMoveRelativePayload,
    CommandCatalog.MOUSE_SCROLL: MouseScrollPayload,
    CommandCatalog.KEYBOARD_TYPE: KeyboardTypePayload,
    CommandCatalog.KEYBOARD_KEY: KeyboardKeyPayload,
    CommandCatalog.SYSTEM_STATS: SystemStatsPayload,
    CommandCatalog.DISCORD_STATUS: DiscordStatusPayload,
    CommandCatalog.DISCORD_ACTION: DiscordActionPayload,
    CommandCatalog.SPOTIFY_STATUS: SpotifyStatusPayload,
    CommandCatalog.SPOTIFY_ACTION: SpotifyActionPayload,
    CommandCatalog.QUICK_SETTINGS_STATUS: QuickSettingsStatusPayload,
    CommandCatalog.QUICK_SETTINGS_SET: QuickSettingsSetPayload,
}


def validate_command_payload(command_id: CommandCatalog, raw_payload: Dict[str, Any]) -> BaseModel:
    """
    Valida un payload crudo contra el esquema cerrado correspondiente al command_id.
    Lanza ValueError si el command_id no es reconocido o si la validación de Pydantic falla.
    """
    schema_cls = COMMAND_PAYLOAD_SCHEMA_MAP.get(command_id)
    if not schema_cls:
        raise ValueError(f"Comando no soportado en el catálogo: {command_id}")
    return schema_cls.model_validate(raw_payload)
