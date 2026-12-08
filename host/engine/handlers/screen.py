"""
Manejador de captura de pantalla en vivo de altos FPS (30-60 FPS) con soporte multimonitor.
- Reutiliza una única instancia de mss.mss() por hilo de captura (threading.local) para eliminar
  el coste de crear/destruir contextos GDI en cada fotograma.
- Conversión directa sin copias innecesarias (Image.frombuffer) + escalado BILINEAR rápido.
- Compresión JPEG optimizada para vídeo en tiempo real (subsampling=2 / 4:2:0, optimize=False).
- Caché acotada con muestreo miniatura (48x27) para evitar recomprimir fotogramas estáticos.
"""

import base64
import hashlib
import io
import logging
import threading
import time
from typing import Dict, Any, List

from host.engine.handlers.mouse import make_process_dpi_aware

logger = logging.getLogger("RemoteControler.ScreenHandler")

# Instancia persistente de MSS por hilo de trabajo (asyncio.to_thread)
_thread_local_mss = threading.local()

# Caché acotada de último frame por configuración para evitar recomprimir frames estáticos (ahorro de CPU/RAM)
_LAST_FRAME_CACHE_LOCK = threading.Lock()
_LAST_FRAME_CACHE: Dict[str, Dict[str, Any]] = {}
_MAX_FRAME_CACHE_ENTRIES = 8


class ScreenCaptureError(Exception):
    """Excepción para fallos al capturar el frame de pantalla."""
    pass


def _get_thread_mss():
    """Devuelve (o crea una sola vez) la instancia de mss.MSS() reutilizable para el hilo actual."""
    sct = getattr(_thread_local_mss, "sct", None)
    if sct is None:
        import mss
        sct = mss.MSS()
        _thread_local_mss.sct = sct
    return sct


def close_thread_mss() -> None:
    """Cierra y limpia de forma segura la instancia MSS del hilo actual (p. ej. tras error de cambio de modo)."""
    sct = getattr(_thread_local_mss, "sct", None)
    if sct is not None:
        try:
            sct.close()
        except Exception as _exc:

            logger.debug("Excepción controlada en screen: %s", type(_exc).__name__)
        _thread_local_mss.sct = None


def capture_screen_jpeg(
    max_width: int = 1280,
    max_height: int = 720,
    quality: int = 70,
    monitor_index: int = 1,
) -> Dict[str, Any]:
    """
    Captura la pantalla solicitada (1=monitor principal, 2..N=secundarios, 0=todas combinadas),
    la escala conservando la relación de aspecto con BILINEAR y retorna la imagen JPEG 4:2:0 en Base64
    junto con la información descriptiva de los monitores disponibles.
    """
    img = None
    monitor_count = 1
    selected_index = 1
    monitors_info: List[Dict[str, Any]] = []

    make_process_dpi_aware()

    # 1. Captura de ultra baja latencia reutilizando mss.mss() por hilo
    try:
        sct = _get_thread_mss()
        monitors = sct.monitors
        total_monitors = len(monitors)
        if total_monitors > 1:
            monitor_count = total_monitors - 1
            for i in range(1, total_monitors):
                m = monitors[i]
                monitors_info.append({
                    "index": i,
                    "width": m["width"],
                    "height": m["height"],
                    "is_primary": m.get("is_primary", i == 1),
                })
        else:
            monitor_count = 1
            if total_monitors == 1:
                monitors_info.append({
                    "index": 1,
                    "width": monitors[0]["width"],
                    "height": monitors[0]["height"],
                    "is_primary": True,
                })

        if monitor_index == 0:
            selected_index = 0
        elif 1 <= monitor_index <= monitor_count:
            selected_index = monitor_index
        else:
            selected_index = 1 if total_monitors > 1 else 0

        target_monitor = monitors[selected_index]
        raw = sct.grab(target_monitor)

        from PIL import Image
        # frombuffer evita una copia extra del búfer BGRA completo por fotograma
        img = Image.frombuffer("RGB", raw.size, raw.bgra, "raw", "BGRX", 0, 1)
    except Exception as e:
        logger.debug("Captura nativa MSS falló (%s); reiniciando contexto y probando fallback.", e)
        close_thread_mss()

    # 2. Fallback con PIL ImageGrab si MSS falló
    if img is None:
        try:
            from PIL import ImageGrab
            img = ImageGrab.grab(all_screens=(monitor_index == 0))
            selected_index = 1
            monitor_count = 1
            monitors_info = [{"index": 1, "width": img.width, "height": img.height, "is_primary": True}]
        except Exception as e:
            logger.debug("ImageGrab fallback falló: %s", e)

    # 3. Fallback de contingencia (pantalla bloqueada o entorno headless en CI/CD)
    if img is None:
        try:
            from PIL import Image, ImageDraw
            img = Image.new("RGB", (max_width, max_height), color=(15, 17, 23))
            draw = ImageDraw.Draw(img)
            text = f"Pantalla {monitor_index} no disponible / Sesion bloqueada"
            draw.text((max_width // 4, max_height // 2), text, fill=(148, 163, 184))
            selected_index = monitor_index
            monitor_count = 1
            monitors_info = [{"index": 1, "width": max_width, "height": max_height, "is_primary": True}]
        except Exception as e:
            raise ScreenCaptureError(f"Error crítico al generar frame de pantalla: {e}") from e

    # Redimensionar solo si excede los límites solicitados, usando BILINEAR de alta velocidad
    from PIL import Image
    if img.width > max_width or img.height > max_height:
        scale = min(max_width / img.width, max_height / img.height)
        new_w = max(1, int(img.width * scale))
        new_h = max(1, int(img.height * scale))
        img = img.resize((new_w, new_h), Image.Resampling.BILINEAR)

    cache_key = f"{selected_index}:{max_width}:{max_height}:{quality}"
    # Muestreo ultrarrápido sobre miniatura 48x27 (~3.8 KB en vez de copiar 2.7 MB de RGB)
    thumb_bytes = img.resize((48, 27), Image.Resampling.NEAREST).tobytes()
    frame_digest = hashlib.blake2b(thumb_bytes, digest_size=12).hexdigest()
    now_ts = time.monotonic()

    with _LAST_FRAME_CACHE_LOCK:
        cached = _LAST_FRAME_CACHE.get(cache_key)
    if cached and cached.get("digest") == frame_digest and (now_ts - cached.get("ts", 0.0)) < 1.5:
        b64_frame = cached["b64_frame"]
    else:
        buffer = io.BytesIO()
        # subsampling=2 (4:2:0) + optimize=False maximiza FPS y reduce ~30% el tamaño del JPEG
        img.save(
            buffer,
            format="JPEG",
            quality=quality,
            subsampling=2,
            optimize=False,
        )
        b64_frame = base64.b64encode(buffer.getvalue()).decode("ascii")
        with _LAST_FRAME_CACHE_LOCK:
            if len(_LAST_FRAME_CACHE) >= _MAX_FRAME_CACHE_ENTRIES and cache_key not in _LAST_FRAME_CACHE:
                oldest_key = min(_LAST_FRAME_CACHE, key=lambda k: _LAST_FRAME_CACHE[k].get("ts", 0.0))
                _LAST_FRAME_CACHE.pop(oldest_key, None)
            _LAST_FRAME_CACHE[cache_key] = {
                "digest": frame_digest,
                "b64_frame": b64_frame,
                "ts": now_ts,
            }

    return {
        "frame": b64_frame,
        "width": img.width,
        "height": img.height,
        "monitor_index": selected_index,
        "monitor_count": monitor_count,
        "monitors": monitors_info,
    }
