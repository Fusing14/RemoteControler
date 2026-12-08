"""
Manejador de recepción y reproducción de audio en tiempo real de baja latencia (Intercom / Streaming).
Optimizaciones:
- Bloques óptimos de baja latencia (20–40 ms: 960 frames @ 48 kHz / 1024 frames @ 44.1 kHz)
  sin resampling costoso.
- Reproducción continua sin cortes ni chasquidos en Windows mediante Win32 winmm.dll (waveOutOpen /
  waveOutWrite con cola de buffers preparados y auto-liberación por inactividad), con fallback a winsound.
- Cola estrictamente acotada (bounded queue) + descarte de paquetes antiguos por edad (>160ms) para
  impedir que se acumulen segundos de desfase si la red fluctúa.
"""

import base64
import ctypes
from ctypes import wintypes
import logging
import os
import queue
import struct
import sys
import threading
import time
from typing import List, Optional, Tuple

logger = logging.getLogger("RemoteControler.AudioStream")

# Parámetros óptimos de baja latencia (20 ms @ 48 kHz = 960 frames * 2 bytes = 1920 bytes)
DEFAULT_SAMPLE_RATE = 48000
OPTIMAL_CHUNK_FRAMES = 960
MAX_QUEUE_CHUNKS = 8
DROP_THRESHOLD_CHUNKS = 4
MAX_CHUNK_AGE_SECONDS = 0.16
IDLE_CLOSE_SECONDS = 2.0

# Constantes Win32 winmm waveOut
WAVE_MAPPER = 0xFFFFFFFF
WAVE_FORMAT_PCM = 1
WHDR_DONE = 0x00000001
MMSYSERR_NOERROR = 0


class AudioStreamError(Exception):
    """Excepción para fallos en el procesamiento o reproducción del flujo de audio."""
    pass


class _WAVEFORMATEX(ctypes.Structure):
    _fields_ = [
        ("wFormatTag", wintypes.WORD),
        ("nChannels", wintypes.WORD),
        ("nSamplesPerSec", wintypes.DWORD),
        ("nAvgBytesPerSec", wintypes.DWORD),
        ("nBlockAlign", wintypes.WORD),
        ("wBitsPerSample", wintypes.WORD),
        ("cbSize", wintypes.WORD),
    ]


class _WAVEHDR(ctypes.Structure):
    _fields_ = [
        ("lpData", ctypes.c_char_p),
        ("dwBufferLength", wintypes.DWORD),
        ("dwBytesRecorded", wintypes.DWORD),
        ("dwUser", ctypes.c_size_t),
        ("dwFlags", wintypes.DWORD),
        ("dwLoops", wintypes.DWORD),
        ("lpNext", ctypes.c_void_p),
        ("reserved", ctypes.c_size_t),
    ]


class _WinMMWaveOutPlayer:
    """
    Reproductor continuo de baja latencia usando Win32 winmm.dll waveOut.
    Mantiene el dispositivo abierto mientras llegan paquetes de 20–40ms eliminando
    los chasquidos y pausas de apertura/cierre de winsound.PlaySound.
    """

    def __init__(self) -> None:
        self._hwo: Optional[int] = None
        self._sample_rate: Optional[int] = None
        self._channels: Optional[int] = None
        self._in_flight: List[Tuple[_WAVEHDR, ctypes.Array]] = []
        self._winmm = None
        if sys.platform == "win32":
            try:
                winmm = ctypes.windll.winmm
                winmm.waveOutOpen.argtypes = [
                    ctypes.POINTER(wintypes.HANDLE),
                    wintypes.UINT,
                    ctypes.POINTER(_WAVEFORMATEX),
                    ctypes.c_size_t,
                    ctypes.c_size_t,
                    wintypes.DWORD,
                ]
                winmm.waveOutOpen.restype = wintypes.UINT
                winmm.waveOutPrepareHeader.argtypes = [wintypes.HANDLE, ctypes.POINTER(_WAVEHDR), wintypes.UINT]
                winmm.waveOutPrepareHeader.restype = wintypes.UINT
                winmm.waveOutWrite.argtypes = [wintypes.HANDLE, ctypes.POINTER(_WAVEHDR), wintypes.UINT]
                winmm.waveOutWrite.restype = wintypes.UINT
                winmm.waveOutUnprepareHeader.argtypes = [wintypes.HANDLE, ctypes.POINTER(_WAVEHDR), wintypes.UINT]
                winmm.waveOutUnprepareHeader.restype = wintypes.UINT
                winmm.waveOutReset.argtypes = [wintypes.HANDLE]
                winmm.waveOutReset.restype = wintypes.UINT
                winmm.waveOutClose.argtypes = [wintypes.HANDLE]
                winmm.waveOutClose.restype = wintypes.UINT
                self._winmm = winmm
            except Exception as e:
                logger.debug("winmm waveOut no disponible: %s", e)
                self._winmm = None

    def _reclaim_done_buffers(self) -> None:
        if not self._winmm or not self._hwo:
            return
        remaining: List[Tuple[_WAVEHDR, ctypes.Array]] = []
        for hdr, buf in self._in_flight:
            if hdr.dwFlags & WHDR_DONE:
                try:
                    self._winmm.waveOutUnprepareHeader(
                        wintypes.HANDLE(self._hwo),
                        ctypes.byref(hdr),
                        ctypes.sizeof(_WAVEHDR),
                    )
                except Exception as _exc:

                    logger.debug("Excepción controlada en audio_stream: %s", type(_exc).__name__)
            else:
                remaining.append((hdr, buf))
        self._in_flight = remaining

    def _ensure_open(self, sample_rate: int, channels: int) -> bool:
        if not self._winmm:
            return False
        if self._hwo and self._sample_rate == sample_rate and self._channels == channels:
            return True

        self.close()
        wfx = _WAVEFORMATEX()
        wfx.wFormatTag = WAVE_FORMAT_PCM
        wfx.nChannels = channels
        wfx.nSamplesPerSec = sample_rate
        wfx.wBitsPerSample = 16
        wfx.nBlockAlign = channels * 2
        wfx.nAvgBytesPerSec = sample_rate * wfx.nBlockAlign
        wfx.cbSize = 0

        hwo = wintypes.HANDLE()
        res = self._winmm.waveOutOpen(
            ctypes.byref(hwo),
            WAVE_MAPPER,
            ctypes.byref(wfx),
            0,
            0,
            0,
        )
        if res != MMSYSERR_NOERROR or not hwo.value:
            return False

        self._hwo = int(hwo.value)
        self._sample_rate = sample_rate
        self._channels = channels
        return True

    def write_pcm(self, raw_pcm: bytes, sample_rate: int, channels: int) -> bool:
        """Envía un bloque PCM al dispositivo waveOut sin bloquear ni reabrir el stream."""
        if not raw_pcm or not self._ensure_open(sample_rate, channels):
            return False

        self._reclaim_done_buffers()
        # Evitar acumular buffers hardware si el dispositivo se atasca
        if len(self._in_flight) >= DROP_THRESHOLD_CHUNKS:
            return True

        buf = ctypes.create_string_buffer(raw_pcm, len(raw_pcm))
        hdr = _WAVEHDR()
        hdr.lpData = ctypes.cast(buf, ctypes.c_char_p)
        hdr.dwBufferLength = len(raw_pcm)
        hdr.dwFlags = 0

        assert self._winmm is not None and self._hwo is not None
        if self._winmm.waveOutPrepareHeader(wintypes.HANDLE(self._hwo), ctypes.byref(hdr), ctypes.sizeof(_WAVEHDR)) != MMSYSERR_NOERROR:
            return False
        if self._winmm.waveOutWrite(wintypes.HANDLE(self._hwo), ctypes.byref(hdr), ctypes.sizeof(_WAVEHDR)) != MMSYSERR_NOERROR:
            try:
                self._winmm.waveOutUnprepareHeader(wintypes.HANDLE(self._hwo), ctypes.byref(hdr), ctypes.sizeof(_WAVEHDR))
            except Exception as _exc:

                logger.debug("Excepción controlada en audio_stream: %s", type(_exc).__name__)
            return False

        self._in_flight.append((hdr, buf))
        return True

    def close(self) -> None:
        if not self._winmm or not self._hwo:
            self._in_flight.clear()
            self._hwo = None
            self._sample_rate = None
            self._channels = None
            return
        hwo = wintypes.HANDLE(self._hwo)
        try:
            self._winmm.waveOutReset(hwo)
        except Exception as _exc:

            logger.debug("Excepción controlada en audio_stream: %s", type(_exc).__name__)
        for hdr, _buf in self._in_flight:
            try:
                self._winmm.waveOutUnprepareHeader(hwo, ctypes.byref(hdr), ctypes.sizeof(_WAVEHDR))
            except Exception as _exc:

                logger.debug("Excepción controlada en audio_stream: %s", type(_exc).__name__)
        self._in_flight.clear()
        try:
            self._winmm.waveOutClose(hwo)
        except Exception as _exc:

            logger.debug("Excepción controlada en audio_stream: %s", type(_exc).__name__)
        self._hwo = None
        self._sample_rate = None
        self._channels = None


def _create_wav_header(
    pcm_length: int,
    sample_rate: int = DEFAULT_SAMPLE_RATE,
    channels: int = 1,
    bits_per_sample: int = 16,
) -> bytes:
    """Construye un encabezado RIFF/WAVE estándar de 44 bytes para datos PCM."""
    byte_rate = sample_rate * channels * (bits_per_sample // 8)
    block_align = channels * (bits_per_sample // 8)
    total_chunk_size = 36 + pcm_length

    header = struct.pack(
        "<4sI4s4sIHHIIHH4sI",
        b"RIFF",
        total_chunk_size,
        b"WAVE",
        b"fmt ",
        16,  # Subchunk1Size para formato PCM
        1,   # AudioFormat (1 = PCM lineal sin compresión)
        channels,
        sample_rate,
        byte_rate,
        block_align,
        bits_per_sample,
        b"data",
        pcm_length,
    )
    return header


class AudioPlayerWorker:
    """
    Reproductor de audio en segundo plano con cola estrictamente acotada (bounded queue)
    para baja latencia (<80ms). Descarta paquetes antiguos o expirados cuando la red o el
    dispositivo se retrasan para impedir acumulación de lag.
    """

    _instance: Optional["AudioPlayerWorker"] = None
    _lock = threading.Lock()

    def __init__(
        self,
        max_queue_size: int = MAX_QUEUE_CHUNKS,
        drop_threshold: int = DROP_THRESHOLD_CHUNKS,
        max_chunk_age_seconds: float = MAX_CHUNK_AGE_SECONDS,
        start_thread: bool = True,
    ) -> None:
        self._max_queue_size = max(2, int(max_queue_size))
        self._drop_threshold = max(1, min(int(drop_threshold), self._max_queue_size))
        self._max_chunk_age_seconds = max(0.04, float(max_chunk_age_seconds))
        self._queue: queue.Queue = queue.Queue(maxsize=self._max_queue_size)
        self._dropped_chunks: int = 0
        self._stats_lock = threading.Lock()
        self._is_running = True
        self._wave_player = _WinMMWaveOutPlayer()
        self._last_play_ts: float = 0.0
        self._thread: Optional[threading.Thread] = None
        if start_thread:
            self._thread = threading.Thread(
                target=self._worker_loop,
                daemon=True,
                name="AudioPlayerWorker",
            )
            self._thread.start()

    @classmethod
    def get_instance(cls) -> "AudioPlayerWorker":
        with cls._lock:
            if cls._instance is None:
                cls._instance = AudioPlayerWorker()
            return cls._instance

    @property
    def dropped_chunks(self) -> int:
        with self._stats_lock:
            return self._dropped_chunks

    @property
    def queue_size(self) -> int:
        return self._queue.qsize()

    def clear_queue(self) -> int:
        """Limpia inmediatamente todos los fragmentos pendientes en cola."""
        cleared = 0
        while True:
            try:
                self._queue.get_nowait()
                self._queue.task_done()
                cleared += 1
            except queue.Empty:
                break
        return cleared

    def stop(self) -> None:
        """Detiene el worker y libera inmediatamente el dispositivo de audio y buffers."""
        self._is_running = False
        self.clear_queue()
        self._wave_player.close()

    def _play_pcm_block(self, raw_pcm: bytes, sample_rate: int, channels: int) -> None:
        if sys.platform != "win32" or os.environ.get("PYTEST_CURRENT_TEST"):
            return
        if self._wave_player.write_pcm(raw_pcm, sample_rate, channels):
            return
        # Fallback limpio a winsound si waveOut falló
        import winsound
        header = _create_wav_header(
            pcm_length=len(raw_pcm),
            sample_rate=sample_rate,
            channels=channels,
            bits_per_sample=16,
        )
        winsound.PlaySound(header + raw_pcm, winsound.SND_MEMORY)

    def _worker_loop(self) -> None:
        while self._is_running:
            try:
                raw_pcm, sample_rate, channels, enqueued_at = self._queue.get(timeout=0.35)
            except queue.Empty:
                if self._last_play_ts and (time.monotonic() - self._last_play_ts) >= IDLE_CLOSE_SECONDS:
                    self._wave_player.close()
                    self._last_play_ts = 0.0
                continue

            try:
                # Descartar paquetes vencidos para mantener sincronización estricta en vivo
                if (time.monotonic() - enqueued_at) > self._max_chunk_age_seconds:
                    with self._stats_lock:
                        self._dropped_chunks += 1
                    continue

                self._play_pcm_block(raw_pcm, sample_rate, channels)
                self._last_play_ts = time.monotonic()
            except Exception as e:
                logger.warning("Fallo al reproducir fragmento de audio: %s", e)
            finally:
                self._queue.task_done()

    def enqueue_chunk(
        self,
        raw_pcm: bytes,
        sample_rate: int = DEFAULT_SAMPLE_RATE,
        channels: int = 1,
    ) -> None:
        if not raw_pcm:
            return

        # Cola estrictamente acotada: descartar los fragmentos más antiguos ante congestión
        while self._queue.qsize() >= self._drop_threshold:
            try:
                self._queue.get_nowait()
                self._queue.task_done()
                with self._stats_lock:
                    self._dropped_chunks += 1
            except queue.Empty:
                break

        try:
            self._queue.put_nowait((raw_pcm, sample_rate, channels, time.monotonic()))
        except queue.Full:
            with self._stats_lock:
                self._dropped_chunks += 1


def play_audio_chunk(
    audio_b64: str,
    sample_rate: int = DEFAULT_SAMPLE_RATE,
    channels: int = 1,
) -> None:
    """
    Decodifica y encola un fragmento de audio PCM recibido para reproducción de baja latencia.
    """
    if len(audio_b64) > 32768:
        raise AudioStreamError("Fragmento de audio codificado excede el tamaño máximo permitido (32 KB).")

    try:
        raw_pcm = base64.b64decode(audio_b64, validate=True)
    except Exception as e:
        raise AudioStreamError(f"Datos de audio Base64 inválidos: {e}") from e

    if len(raw_pcm) > 32768:
        raise AudioStreamError("Fragmento de audio PCM decodificado excede el límite máximo (32 KB).")

    player = AudioPlayerWorker.get_instance()
    player.enqueue_chunk(raw_pcm, sample_rate=sample_rate, channels=channels)


def release_audio_stream() -> None:
    """Libera de forma limpia el dispositivo de audio y la cola si el worker está activo."""
    with AudioPlayerWorker._lock:
        if AudioPlayerWorker._instance is not None:
            AudioPlayerWorker._instance.stop()
            AudioPlayerWorker._instance = None
