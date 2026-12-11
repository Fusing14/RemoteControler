/// Modelos de datos puros en Dart para Mezclador de Audio, Trackpad/Teclado y Monitor de Sistema.
/// Sin dependencias de Flutter para permitir pruebas unitarias rápidas en Dart puro.
library;

/// Sesión individual de audio en Windows (ej. Spotify, Chrome, Discord).
class AudioSessionInfo {
  final int pid;
  final String name;
  final String displayName;
  final double volume;
  final bool muted;

  const AudioSessionInfo({
    required this.pid,
    required this.name,
    required this.displayName,
    required this.volume,
    required this.muted,
  });

  AudioSessionInfo copyWith({
    double? volume,
    bool? muted,
  }) {
    return AudioSessionInfo(
      pid: pid,
      name: name,
      displayName: displayName,
      volume: (volume ?? this.volume).clamp(0.0, 1.0),
      muted: muted ?? this.muted,
    );
  }

  factory AudioSessionInfo.fromMap(Map<String, dynamic> map) {
    final rawVol = (map['volume'] as num?)?.toDouble() ?? 1.0;
    final exeName = (map['name'] as String? ?? 'app.exe').trim();
    return AudioSessionInfo(
      pid: (map['pid'] as num?)?.toInt() ?? 0,
      name: exeName,
      displayName: (map['display_name'] as String? ?? exeName).trim(),
      volume: rawVol.clamp(0.0, 1.0),
      muted: map['muted'] == true,
    );
  }
}

/// Estado completo del mezclador de audio devuelto por `AUDIO_SESSIONS_LIST`.
class AudioMixerState {
  final bool available;
  final String? message;
  final double masterVolume;
  final bool masterMuted;
  final List<AudioSessionInfo> sessions;

  const AudioMixerState({
    required this.available,
    this.message,
    required this.masterVolume,
    required this.masterMuted,
    required this.sessions,
  });

  factory AudioMixerState.fromMap(Map<String, dynamic> data) {
    final rawSessions = data['sessions'] as List<dynamic>? ?? const [];
    return AudioMixerState(
      available: data['available'] != false,
      message: data['message'] as String?,
      masterVolume:
          ((data['master_volume'] as num?)?.toDouble() ?? 1.0).clamp(0.0, 1.0),
      masterMuted: data['master_muted'] == true,
      sessions: rawSessions
          .whereType<Map<String, dynamic>>()
          .map(AudioSessionInfo.fromMap)
          .toList(),
    );
  }
}

/// Validadores y constantes Zero-Trust para Trackpad y Teclado Remoto.
class InputPadHelper {
  static const Set<String> allowedSpecialKeys = {
    'enter',
    'backspace',
    'tab',
    'escape',
    'space',
    'up',
    'down',
    'left',
    'right',
    'delete',
    'copy',
    'paste',
    'undo',
    'select_all',
    'win_d',
    'alt_tab',
  };

  static int clampMoveDelta(num delta) => delta.round().clamp(-500, 500);
  static int clampScrollDelta(num delta) => delta.round().clamp(-2400, 2400);

  static bool isAllowedSpecialKey(String key) =>
      allowedSpecialKeys.contains(key.trim().toLowerCase());

  static Map<String, dynamic> buildMovePayload(num dx, num dy) => {
        'dx': clampMoveDelta(dx),
        'dy': clampMoveDelta(dy),
      };

  static Map<String, dynamic> buildScrollPayload(
          {num deltaY = 0, num deltaX = 0}) =>
      {
        'delta_y': clampScrollDelta(deltaY),
        'delta_x': clampScrollDelta(deltaX),
      };

  static Map<String, dynamic> buildKeyboardKeyPayload(String key) {
    final clean = key.trim().toLowerCase();
    if (!isAllowedSpecialKey(clean)) {
      throw ArgumentError('Tecla especial no autorizada: $key');
    }
    return {'key': clean};
  }
}

/// Acumulador de deltas de alta frecuencia (90–120 Hz) con curva suave de aceleración
/// para Trackpad y Scroll: preserva restos sub-píxel en movimientos lentos y acelera
/// suavemente en desplazamientos rápidos sin enviar paquetes redundantes.
class TouchpadDeltaCoalescer {
  double _pendingDx = 0.0;
  double _pendingDy = 0.0;
  double _pendingScrollY = 0.0;
  double _pendingScrollX = 0.0;

  bool get hasPendingMove => _pendingDx.round() != 0 || _pendingDy.round() != 0;

  bool get hasPendingScroll =>
      _pendingScrollY.round() != 0 || _pendingScrollX.round() != 0;

  /// Curva progresiva de aceleración:
  /// - Movimientos finos (<2.5 px): precisión 1:1 (~0.85x–1.0x)
  /// - Movimientos rápidos: aceleración suave acotada hasta 2.55x
  static double computeAccelerationGain(double speedPx) {
    final s = speedPx.abs();
    if (s <= 1.5) return 0.85;
    if (s <= 3.5) {
      return 0.85 + ((s - 1.5) / 2.0) * 0.15;
    }
    final boost = 1.0 + ((s - 3.5) * 0.095);
    return boost.clamp(1.0, 2.55);
  }

  /// Acumula desplazamiento relativo del puntero aplicando sensibilidad y curva de aceleración.
  void addMove(double dx, double dy, {double sensitivity = 1.6}) {
    if (dx == 0.0 && dy == 0.0) return;
    final speed = dx.abs() > dy.abs()
        ? dx.abs() + 0.4 * dy.abs()
        : dy.abs() + 0.4 * dx.abs();
    final gain = computeAccelerationGain(speed) * sensitivity;
    _pendingDx += dx * gain;
    _pendingDy += dy * gain;
  }

  /// Acumula desplazamiento de scroll continuo (vertical / horizontal).
  void addScroll({double deltaY = 0.0, double deltaX = 0.0}) {
    _pendingScrollY += deltaY;
    _pendingScrollX += deltaX;
  }

  /// Extrae y reinicia los píxeles enteros acumulados (conservando el residuo fraccional)
  /// acotados al contrato Zero-Trust [-500, 500]. Retorna null si no hay movimiento real.
  ({int dx, int dy})? takePendingMove() {
    final rawDx = _pendingDx.round();
    final rawDy = _pendingDy.round();
    if (rawDx == 0 && rawDy == 0) return null;

    final clampedDx = InputPadHelper.clampMoveDelta(rawDx);
    final clampedDy = InputPadHelper.clampMoveDelta(rawDy);
    _pendingDx -= clampedDx;
    _pendingDy -= clampedDy;
    return (dx: clampedDx, dy: clampedDy);
  }

  /// Extrae y reinicia el scroll acumulado acotado a [-2400, 2400].
  /// Retorna null si no hay delta real.
  ({int deltaY, int deltaX})? takePendingScroll() {
    final rawY = _pendingScrollY.round();
    final rawX = _pendingScrollX.round();
    if (rawY == 0 && rawX == 0) return null;

    final clampedY = InputPadHelper.clampScrollDelta(rawY);
    final clampedX = InputPadHelper.clampScrollDelta(rawX);
    _pendingScrollY -= clampedY;
    _pendingScrollX -= clampedX;
    return (deltaY: clampedY, deltaX: clampedX);
  }

  void clear() {
    _pendingDx = 0.0;
    _pendingDy = 0.0;
    _pendingScrollY = 0.0;
    _pendingScrollX = 0.0;
  }
}

/// Jitter buffer ligero acotado para audio en tiempo real (Intercom / Streaming).
/// Absorbe micro-variaciones de red sin cortes y descarta bloques antiguos cuando
/// la red sufre picos de latencia para evitar acumulación de desfase.
class AudioJitterBuffer<T> {
  final int maxBufferedChunks;
  final int maxChunkAgeMs;
  final List<({T payload, int timestampMs})> _queue = [];
  int _droppedCount = 0;

  AudioJitterBuffer({
    this.maxBufferedChunks = 4,
    this.maxChunkAgeMs = 140,
  });

  int get length => _queue.length;
  int get droppedCount => _droppedCount;
  bool get isEmpty => _queue.isEmpty;

  /// Encola un fragmento de audio descartando primero fragmentos expirados o excedentes.
  void push(T payload, {int? nowMs}) {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    _evictStale(now);
    while (_queue.length >= maxBufferedChunks && _queue.isNotEmpty) {
      _queue.removeAt(0);
      _droppedCount++;
    }
    _queue.add((payload: payload, timestampMs: now));
  }

  /// Extrae el siguiente fragmento fresco listo para enviar/reproducir (o null si vacío).
  T? pop({int? nowMs}) {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    _evictStale(now);
    if (_queue.isEmpty) return null;
    return _queue.removeAt(0).payload;
  }

  void _evictStale(int nowMs) {
    while (_queue.isNotEmpty &&
        (nowMs - _queue.first.timestampMs) > maxChunkAgeMs) {
      _queue.removeAt(0);
      _droppedCount++;
    }
  }

  /// Libera inmediatamente todos los buffers en memoria (al pausar o salir).
  void clear() {
    _queue.clear();
  }
}

/// Instantánea de métricas del sistema devuelta por `SYSTEM_STATS`.
class SystemStatsSnapshot {
  final double cpuPercent;
  final double? cpuFreqMhz;
  final int cpuCoresPhysical;
  final int cpuCoresLogical;
  final double? cpuTempC;

  final double ramUsedGb;
  final double ramTotalGb;
  final double ramPercent;

  final String? gpuName;
  final double? gpuUsagePercent;
  final double? gpuTempC;
  final double? gpuVramUsedMb;
  final double? gpuVramTotalMb;

  final String diskDrive;
  final double diskUsedGb;
  final double diskFreeGb;
  final double diskTotalGb;
  final double diskPercent;

  final double netUploadKbps;
  final double netDownloadKbps;
  final int uptimeSeconds;

  const SystemStatsSnapshot({
    required this.cpuPercent,
    this.cpuFreqMhz,
    required this.cpuCoresPhysical,
    required this.cpuCoresLogical,
    this.cpuTempC,
    required this.ramUsedGb,
    required this.ramTotalGb,
    required this.ramPercent,
    this.gpuName,
    this.gpuUsagePercent,
    this.gpuTempC,
    this.gpuVramUsedMb,
    this.gpuVramTotalMb,
    required this.diskDrive,
    required this.diskUsedGb,
    required this.diskFreeGb,
    required this.diskTotalGb,
    required this.diskPercent,
    required this.netUploadKbps,
    required this.netDownloadKbps,
    required this.uptimeSeconds,
  });

  factory SystemStatsSnapshot.fromMap(Map<String, dynamic> data) {
    final cpu = data['cpu'] as Map<String, dynamic>? ?? const {};
    final ram = data['ram'] as Map<String, dynamic>? ?? const {};
    final gpu = data['gpu'] as Map<String, dynamic>? ?? const {};
    final disk = data['disk'] as Map<String, dynamic>? ?? const {};
    final net = data['network'] as Map<String, dynamic>? ?? const {};

    return SystemStatsSnapshot(
      cpuPercent:
          ((cpu['percent'] as num?)?.toDouble() ?? 0.0).clamp(0.0, 100.0),
      cpuFreqMhz: (cpu['freq_mhz'] as num?)?.toDouble(),
      cpuCoresPhysical: (cpu['cores_physical'] as num?)?.toInt() ?? 1,
      cpuCoresLogical: (cpu['cores_logical'] as num?)?.toInt() ?? 1,
      cpuTempC: (cpu['temp_c'] as num?)?.toDouble(),
      ramUsedGb: (ram['used_gb'] as num?)?.toDouble() ?? 0.0,
      ramTotalGb: (ram['total_gb'] as num?)?.toDouble() ?? 0.0,
      ramPercent:
          ((ram['percent'] as num?)?.toDouble() ?? 0.0).clamp(0.0, 100.0),
      gpuName: gpu['name'] as String?,
      gpuUsagePercent: (gpu['usage_percent'] as num?)?.toDouble(),
      gpuTempC: (gpu['temp_c'] as num?)?.toDouble(),
      gpuVramUsedMb: (gpu['vram_used_mb'] as num?)?.toDouble(),
      gpuVramTotalMb: (gpu['vram_total_mb'] as num?)?.toDouble(),
      diskDrive: disk['drive'] as String? ?? r'C:\',
      diskUsedGb: (disk['used_gb'] as num?)?.toDouble() ?? 0.0,
      diskFreeGb: (disk['free_gb'] as num?)?.toDouble() ?? 0.0,
      diskTotalGb: (disk['total_gb'] as num?)?.toDouble() ?? 0.0,
      diskPercent:
          ((disk['percent'] as num?)?.toDouble() ?? 0.0).clamp(0.0, 100.0),
      netUploadKbps:
          ((net['upload_kbps'] as num?)?.toDouble() ?? 0.0).clamp(0.0, 1e9),
      netDownloadKbps:
          ((net['download_kbps'] as num?)?.toDouble() ?? 0.0).clamp(0.0, 1e9),
      uptimeSeconds:
          ((data['uptime_seconds'] as num?)?.toInt() ?? 0).clamp(0, 1000000000),
    );
  }

  /// Formatea el tiempo encendido en texto compacto legible (ej. "2d 4h 15m" o "38m").
  String get formattedUptime {
    final days = uptimeSeconds ~/ 86400;
    final hours = (uptimeSeconds % 86400) ~/ 3600;
    final minutes = (uptimeSeconds % 3600) ~/ 60;
    if (days > 0) return '${days}d ${hours}h ${minutes}m';
    if (hours > 0) return '${hours}h ${minutes}m';
    return '${minutes}m';
  }

  /// Formatea velocidades de red en KB/s o MB/s automáticamente.
  static String formatNetSpeed(double kbps) {
    if (kbps >= 1024.0) {
      return '${(kbps / 1024.0).toStringAsFixed(2)} MB/s';
    }
    return '${kbps.toStringAsFixed(1)} KB/s';
  }
}

/// Participante individual en una llamada o canal de voz de Discord.
class DiscordParticipant {
  final String id;
  final String name;
  final bool speaking;
  final bool muted;
  final bool deafened;

  const DiscordParticipant({
    required this.id,
    required this.name,
    required this.speaking,
    required this.muted,
    required this.deafened,
  });

  factory DiscordParticipant.fromMap(Map<String, dynamic> map) {
    final rawId = map['id']?.toString().trim() ?? '';
    final rawName = map['name']?.toString().trim() ?? '';
    return DiscordParticipant(
      id: rawId,
      name: rawName.isNotEmpty ? rawName : 'Usuario',
      speaking: map['speaking'] == true,
      muted: map['muted'] == true,
      deafened: map['deafened'] == true,
    );
  }
}

/// Estado de llamada entrante en Discord (solo active == true cuando alguien está llamando).
class DiscordIncomingCall {
  final bool active;
  final String? callerName;
  final String? channelId;

  const DiscordIncomingCall({
    required this.active,
    this.callerName,
    this.channelId,
  });

  static const DiscordIncomingCall inactive =
      DiscordIncomingCall(active: false);

  factory DiscordIncomingCall.fromMap(Map<String, dynamic>? map) {
    if (map == null || map['active'] != true) {
      return DiscordIncomingCall.inactive;
    }
    final caller = map['caller_name']?.toString().trim();
    final chId = map['channel_id']?.toString().trim();
    if ((caller == null || caller.isEmpty) && (chId == null || chId.isEmpty)) {
      return DiscordIncomingCall.inactive;
    }
    return DiscordIncomingCall(
      active: true,
      callerName:
          (caller != null && caller.isNotEmpty) ? caller : 'Llamada entrante',
      channelId: (chId != null && chId.isNotEmpty) ? chId : null,
    );
  }
}

/// Preferencias locales de transmisión Go Live de Discord almacenadas en el Host.
class DiscordStreamConfig {
  final String streamHotkey;
  final String preferredQuality;
  final int preferredFps;
  final bool streamAudio;

  const DiscordStreamConfig({
    required this.streamHotkey,
    required this.preferredQuality,
    required this.preferredFps,
    required this.streamAudio,
  });

  static const String defaultHotkey = 'ctrl+shift+f9';
  static const List<String> allowedQualities = ['720p', '1080p', 'source'];
  static const List<int> allowedFps = [15, 30, 60];
  static const List<String> hotkeyPresets = [
    'ctrl+shift+f9',
    'ctrl+shift+f10',
    'alt+f9',
    'ctrl+alt+f9',
    'ctrl+shift+s',
  ];

  static const DiscordStreamConfig defaults = DiscordStreamConfig(
    streamHotkey: defaultHotkey,
    preferredQuality: '1080p',
    preferredFps: 60,
    streamAudio: true,
  );

  String get qualityLabel {
    switch (preferredQuality) {
      case '720p':
        return '720p';
      case 'source':
        return 'Fuente';
      case '1080p':
      default:
        return '1080p';
    }
  }

  String get formattedHotkey => formatHotkeyLabel(streamHotkey);

  static String formatHotkeyLabel(String raw) {
    final cleaned = raw.trim();
    if (cleaned.isEmpty) return 'Ctrl+Shift+F9';
    return cleaned.split('+').map((token) {
      final t = token.trim().toLowerCase();
      if (t == 'ctrl') return 'Ctrl';
      if (t == 'shift') return 'Shift';
      if (t == 'alt') return 'Alt';
      return t.toUpperCase();
    }).join('+');
  }

  DiscordStreamConfig copyWith({
    String? streamHotkey,
    String? preferredQuality,
    int? preferredFps,
    bool? streamAudio,
  }) {
    return DiscordStreamConfig(
      streamHotkey: streamHotkey ?? this.streamHotkey,
      preferredQuality: preferredQuality ?? this.preferredQuality,
      preferredFps: preferredFps ?? this.preferredFps,
      streamAudio: streamAudio ?? this.streamAudio,
    );
  }

  factory DiscordStreamConfig.fromMap(Map<String, dynamic>? map) {
    if (map == null) return DiscordStreamConfig.defaults;
    final rawHotkey = map['stream_hotkey']?.toString().trim().toLowerCase();
    final rawQuality =
        map['preferred_quality']?.toString().trim().toLowerCase();
    final rawFps = _safeInt(map['preferred_fps'], fallback: 60);
    return DiscordStreamConfig(
      streamHotkey: (rawHotkey != null && rawHotkey.isNotEmpty)
          ? rawHotkey
          : defaultHotkey,
      preferredQuality:
          (rawQuality != null && allowedQualities.contains(rawQuality))
              ? rawQuality
              : '1080p',
      preferredFps: allowedFps.contains(rawFps) ? rawFps : 60,
      streamAudio:
          map['stream_audio'] is bool ? map['stream_audio'] as bool : true,
    );
  }
}

/// Ventana visible en el PC apta para seleccionarse como fuente de transmisión Go Live.
class DiscordStreamWindow {
  final int pid;
  final String title;
  final String processName;

  const DiscordStreamWindow({
    required this.pid,
    required this.title,
    required this.processName,
  });

  String get shortProcessName {
    final trimmed = processName.trim();
    if (trimmed.toLowerCase().endsWith('.exe')) {
      return trimmed.substring(0, trimmed.length - 4);
    }
    return trimmed.isNotEmpty ? trimmed : 'App';
  }

  /// Deduplica una lista de ventanas por PID preservando el orden y filtrando PIDs inválidos.
  static List<DiscordStreamWindow> deduplicateByPid(
    Iterable<DiscordStreamWindow> windows,
  ) {
    final seenPids = <int>{};
    final result = <DiscordStreamWindow>[];
    for (final win in windows) {
      if (win.pid <= 0) continue;
      if (seenPids.add(win.pid)) {
        result.add(win);
      }
    }
    return result;
  }

  /// Resuelve de forma segura la ventana seleccionada contra la lista actual.
  /// Si el PID dejó de existir o es nulo, retorna `null` ("Ventana activa actual").
  static DiscordStreamWindow? resolveValidSelection(
    Iterable<DiscordStreamWindow> windows,
    int? selectedPid,
  ) {
    if (selectedPid == null || selectedPid <= 0) return null;
    for (final win in deduplicateByPid(windows)) {
      if (win.pid == selectedPid) return win;
    }
    return null;
  }

  factory DiscordStreamWindow.fromMap(Map<String, dynamic> map) {
    final pid = _safeInt(map['pid']);
    final rawTitle = map['title']?.toString().trim() ?? '';
    final rawProc = map['process_name']?.toString().trim() ?? '';
    return DiscordStreamWindow(
      pid: pid,
      title: rawTitle.isNotEmpty
          ? rawTitle
          : (rawProc.isNotEmpty ? rawProc : 'Ventana $pid'),
      processName: rawProc.isNotEmpty ? rawProc : 'PID $pid',
    );
  }
}

/// Instantánea completa de estado del controlador de Discord (`DISCORD_STATUS`).
class DiscordStatusSnapshot {
  final bool discordRunning;
  final bool rpcConnected;
  final bool rpcConfigured;
  final bool muted;
  final bool deafened;
  final bool noiseSuppression;
  final bool echoCancellation;
  final bool inVoiceChannel;
  final String? channelName;
  final String? channelId;
  final List<DiscordParticipant> participants;
  final DiscordIncomingCall incomingCall;
  final DiscordStreamConfig streamConfig;
  final List<DiscordStreamWindow> streamWindows;
  final String? setupHint;

  const DiscordStatusSnapshot({
    required this.discordRunning,
    required this.rpcConnected,
    required this.rpcConfigured,
    required this.muted,
    required this.deafened,
    this.noiseSuppression = true,
    this.echoCancellation = true,
    required this.inVoiceChannel,
    this.channelName,
    this.channelId,
    required this.participants,
    required this.incomingCall,
    this.streamConfig = DiscordStreamConfig.defaults,
    this.streamWindows = const [],
    this.setupHint,
  });

  DiscordStatusSnapshot copyWith({
    bool? discordRunning,
    bool? rpcConnected,
    bool? rpcConfigured,
    bool? muted,
    bool? deafened,
    bool? noiseSuppression,
    bool? echoCancellation,
    bool? inVoiceChannel,
    String? channelName,
    bool clearChannelName = false,
    String? channelId,
    bool clearChannelId = false,
    List<DiscordParticipant>? participants,
    DiscordIncomingCall? incomingCall,
    DiscordStreamConfig? streamConfig,
    List<DiscordStreamWindow>? streamWindows,
    String? setupHint,
    bool clearSetupHint = false,
  }) {
    return DiscordStatusSnapshot(
      discordRunning: discordRunning ?? this.discordRunning,
      rpcConnected: rpcConnected ?? this.rpcConnected,
      rpcConfigured: rpcConfigured ?? this.rpcConfigured,
      muted: muted ?? this.muted,
      deafened: deafened ?? this.deafened,
      noiseSuppression: noiseSuppression ?? this.noiseSuppression,
      echoCancellation: echoCancellation ?? this.echoCancellation,
      inVoiceChannel: inVoiceChannel ?? this.inVoiceChannel,
      channelName: clearChannelName ? null : (channelName ?? this.channelName),
      channelId: clearChannelId ? null : (channelId ?? this.channelId),
      participants: participants ?? this.participants,
      incomingCall: incomingCall ?? this.incomingCall,
      streamConfig: streamConfig ?? this.streamConfig,
      streamWindows: streamWindows ?? this.streamWindows,
      setupHint: clearSetupHint ? null : (setupHint ?? this.setupHint),
    );
  }

  static const Set<String> allowedActions = {
    'toggle_mute',
    'toggle_deaf',
    'disconnect',
    'accept_call',
    'reject_call',
    'toggle_stream',
    'focus_discord',
    'set_stream_config',
    'toggle_noise_suppression',
    'toggle_echo_cancellation',
  };

  factory DiscordStatusSnapshot.fromMap(Map<String, dynamic> data) {
    final rawList = data['participants'] as List<dynamic>? ?? const [];
    final rawIncoming = _safeMap(data['incoming_call']);
    final rawStreamConfig = _safeMap(data['stream_config']);
    final rawStreamWindows =
        data['stream_windows'] as List<dynamic>? ?? const [];
    return DiscordStatusSnapshot(
      discordRunning: data['discord_running'] == true,
      rpcConnected: data['rpc_connected'] == true,
      rpcConfigured: data['rpc_configured'] == true,
      muted: data['mute'] == true,
      deafened: data['deaf'] == true,
      noiseSuppression: data['noise_suppression'] is bool
          ? data['noise_suppression'] as bool
          : true,
      echoCancellation: data['echo_cancellation'] is bool
          ? data['echo_cancellation'] as bool
          : true,
      inVoiceChannel: data['in_voice_channel'] == true,
      channelName: data['channel_name']?.toString(),
      channelId: data['channel_id']?.toString(),
      participants: rawList
          .map(_safeMap)
          .whereType<Map<String, dynamic>>()
          .map(DiscordParticipant.fromMap)
          .toList(),
      incomingCall: DiscordIncomingCall.fromMap(rawIncoming),
      streamConfig: DiscordStreamConfig.fromMap(rawStreamConfig),
      streamWindows: DiscordStreamWindow.deduplicateByPid(
        rawStreamWindows
            .map(_safeMap)
            .whereType<Map<String, dynamic>>()
            .map(DiscordStreamWindow.fromMap),
      ),
      setupHint: data['setup_hint']?.toString(),
    );
  }
}

int _safeInt(dynamic value, {int fallback = 0}) {
  if (value is int) return value;
  if (value is num) return value.round();
  if (value is String) {
    final parsed = num.tryParse(value.trim());
    if (parsed != null) return parsed.round();
  }
  return fallback;
}

Map<String, dynamic>? _safeMap(dynamic value) {
  if (value is Map<String, dynamic>) return value;
  if (value is Map) {
    return value.map((k, v) => MapEntry(k.toString(), v));
  }
  return null;
}

/// Elemento individual de la cola de reproducción de Spotify.
class SpotifyQueueItem {
  final String? trackId;
  final String? playUri;
  final String title;
  final String artist;
  final String? album;
  final String? albumArtUrl;
  final int durationMs;

  const SpotifyQueueItem({
    this.trackId,
    this.playUri,
    required this.title,
    required this.artist,
    this.album,
    this.albumArtUrl,
    required this.durationMs,
  });

  factory SpotifyQueueItem.fromMap(Map<String, dynamic> map) {
    final rawTitle = map['title']?.toString().trim() ?? '';
    final rawArtist = map['artist']?.toString().trim() ?? '';
    final rawArt = map['album_art_url']?.toString().trim();
    final rawId = map['track_id']?.toString().trim();
    final rawAlbum = map['album']?.toString().trim();
    final rawDuration = _safeInt(map['duration_ms']);

    return SpotifyQueueItem(
      playUri: RegExp(r'^spotify:track:[A-Za-z0-9]{22}$')
              .hasMatch(map['play_uri']?.toString() ?? '')
          ? map['play_uri'].toString()
          : null,
      trackId: (rawId != null && rawId.isNotEmpty) ? rawId : null,
      title: rawTitle.isNotEmpty ? rawTitle : 'Pista sin título',
      artist: rawArtist.isNotEmpty ? rawArtist : 'Artista desconocido',
      album: (rawAlbum != null && rawAlbum.isNotEmpty) ? rawAlbum : null,
      albumArtUrl:
          (rawArt != null && rawArt.startsWith('https://')) ? rawArt : null,
      durationMs: rawDuration < 0 ? 0 : rawDuration,
    );
  }
}

/// Línea sincronizada con marca temporal (LRC) para letras de Spotify.
class SpotifyLyricLine {
  final int timeMs;
  final String text;

  const SpotifyLyricLine({
    required this.timeMs,
    required this.text,
  });

  factory SpotifyLyricLine.fromMap(Map<String, dynamic> map) {
    final rawMs = _safeInt(map['time_ms']);
    return SpotifyLyricLine(
      timeMs: rawMs < 0 ? 0 : rawMs,
      text: (map['text']?.toString() ?? '').trim(),
    );
  }
}

/// Información de letras devuelta por `SPOTIFY_STATUS` (cacheadas por `track_id` vía LRCLIB).
class SpotifyLyrics {
  final bool available;
  final bool synced;
  final List<SpotifyLyricLine> lines;
  final String plain;

  const SpotifyLyrics({
    required this.available,
    required this.synced,
    required this.lines,
    required this.plain,
  });

  static const SpotifyLyrics unavailable = SpotifyLyrics(
    available: false,
    synced: false,
    lines: [],
    plain: '',
  );

  factory SpotifyLyrics.fromMap(Map<String, dynamic>? map) {
    if (map == null || map['available'] != true) {
      return SpotifyLyrics.unavailable;
    }
    final rawLinesVal = map['lines'];
    final rawLines = rawLinesVal is List ? rawLinesVal : const [];
    final parsedLines = rawLines
        .map(_safeMap)
        .whereType<Map<String, dynamic>>()
        .map(SpotifyLyricLine.fromMap)
        .where((l) => l.text.isNotEmpty)
        .toList()
      ..sort((a, b) => a.timeMs.compareTo(b.timeMs));

    final plain = (map['plain']?.toString() ?? '').trim();
    final isSynced = map['synced'] == true && parsedLines.isNotEmpty;
    if (!isSynced && plain.isEmpty && parsedLines.isEmpty) {
      return SpotifyLyrics.unavailable;
    }

    return SpotifyLyrics(
      available: true,
      synced: isSynced,
      lines: parsedLines,
      plain:
          plain.isNotEmpty ? plain : parsedLines.map((l) => l.text).join('\n'),
    );
  }

  /// Devuelve el índice de la línea sincronizada activa para `progressMs`,
  /// aplicando una compensación ligera (`leadMs`, por defecto 250ms) por latencia de red.
  int activeLineIndex(int progressMs, {int leadMs = 250}) {
    if (!available || !synced || lines.isEmpty) return -1;
    final effectiveMs = progressMs + leadMs;
    var active = -1;
    for (var i = 0; i < lines.length; i++) {
      if (lines[i].timeMs <= effectiveMs) {
        active = i;
      } else {
        break;
      }
    }
    return active;
  }
}

/// Instantánea completa de estado del controlador de Spotify (`SPOTIFY_STATUS`).
class SpotifyStatusSnapshot {
  final bool connected;
  final bool configured;
  final bool basicMode;
  final bool spotifyRunning;
  final bool isPlaying;
  final bool hasActiveTrack;
  final String? trackId;
  final String? title;
  final String? artist;
  final String? album;
  final String? albumArtUrl;
  final int progressMs;
  final int durationMs;
  final bool shuffleState;
  final String repeatState;
  final int volumePercent;
  final String? deviceName;
  final bool? isLiked;
  final List<SpotifyQueueItem> queue;
  final SpotifyLyrics lyrics;
  final String? setupHint;

  const SpotifyStatusSnapshot({
    required this.connected,
    required this.configured,
    required this.basicMode,
    required this.spotifyRunning,
    required this.isPlaying,
    required this.hasActiveTrack,
    this.trackId,
    this.title,
    this.artist,
    this.album,
    this.albumArtUrl,
    required this.progressMs,
    required this.durationMs,
    required this.shuffleState,
    required this.repeatState,
    required this.volumePercent,
    this.deviceName,
    this.isLiked,
    required this.queue,
    required this.lyrics,
    this.setupHint,
  });

  static const Set<String> allowedActions = {
    'play_pause',
    'next',
    'previous',
    'toggle_shuffle',
    'cycle_repeat',
    'seek',
    'set_volume',
    'toggle_like',
  };

  static String nextRepeatState(String current) {
    switch (current.trim().toLowerCase()) {
      case 'off':
        return 'context';
      case 'context':
        return 'track';
      case 'track':
      default:
        return 'off';
    }
  }

  /// Formatea milisegundos en texto limpio `m:ss` (ej. 185000 -> "3:05").
  static String formatDurationMs(int ms) {
    final safeSeconds = (ms < 0 ? 0 : ms) ~/ 1000;
    final minutes = safeSeconds ~/ 60;
    final seconds = safeSeconds % 60;
    return '$minutes:${seconds.toString().padLeft(2, '0')}';
  }

  SpotifyStatusSnapshot copyWith({
    bool? connected,
    bool? configured,
    bool? basicMode,
    bool? spotifyRunning,
    bool? isPlaying,
    bool? hasActiveTrack,
    String? trackId,
    String? title,
    String? artist,
    String? album,
    String? albumArtUrl,
    int? progressMs,
    int? durationMs,
    bool? shuffleState,
    String? repeatState,
    int? volumePercent,
    String? deviceName,
    bool? isLiked,
    bool clearIsLiked = false,
    List<SpotifyQueueItem>? queue,
    SpotifyLyrics? lyrics,
    String? setupHint,
  }) {
    return SpotifyStatusSnapshot(
      connected: connected ?? this.connected,
      configured: configured ?? this.configured,
      basicMode: basicMode ?? this.basicMode,
      spotifyRunning: spotifyRunning ?? this.spotifyRunning,
      isPlaying: isPlaying ?? this.isPlaying,
      hasActiveTrack: hasActiveTrack ?? this.hasActiveTrack,
      trackId: trackId ?? this.trackId,
      title: title ?? this.title,
      artist: artist ?? this.artist,
      album: album ?? this.album,
      albumArtUrl: albumArtUrl ?? this.albumArtUrl,
      progressMs: progressMs ?? this.progressMs,
      durationMs: durationMs ?? this.durationMs,
      shuffleState: shuffleState ?? this.shuffleState,
      repeatState: repeatState ?? this.repeatState,
      volumePercent: (volumePercent ?? this.volumePercent).clamp(0, 100),
      deviceName: deviceName ?? this.deviceName,
      isLiked: clearIsLiked ? null : (isLiked ?? this.isLiked),
      queue: queue ?? this.queue,
      lyrics: lyrics ?? this.lyrics,
      setupHint: setupHint ?? this.setupHint,
    );
  }

  factory SpotifyStatusSnapshot.fromJson(Map<String, dynamic> data) =>
      SpotifyStatusSnapshot.fromMap(data);

  factory SpotifyStatusSnapshot.fromMap(Map<String, dynamic> data) {
    final rawQueueVal = data['queue'];
    final rawQueue = rawQueueVal is List ? rawQueueVal : const [];
    final rawLyrics = _safeMap(data['lyrics']);
    final rawRepeat =
        (data['repeat_state']?.toString() ?? 'off').trim().toLowerCase();
    final safeRepeat =
        (rawRepeat == 'off' || rawRepeat == 'context' || rawRepeat == 'track')
            ? rawRepeat
            : 'off';
    final rawArt = data['album_art_url']?.toString().trim();
    final rawTitle = data['title']?.toString().trim();
    final rawArtist = data['artist']?.toString().trim();
    final rawAlbum = data['album']?.toString().trim();
    final rawTrackId = data['track_id']?.toString().trim();
    final rawDevice = data['device_name']?.toString().trim();
    final rawDuration = _safeInt(data['duration_ms']);
    final rawProgress = _safeInt(data['progress_ms']);
    final safeDuration = rawDuration < 0 ? 0 : rawDuration;
    final safeProgress = rawProgress < 0
        ? 0
        : (safeDuration > 0 && rawProgress > safeDuration
            ? safeDuration
            : rawProgress);
    final isConnected = data['connected'] == true;

    return SpotifyStatusSnapshot(
      connected: isConnected,
      configured: data['configured'] == true,
      basicMode: data['basic_mode'] == true || !isConnected,
      spotifyRunning: data['spotify_running'] == true,
      isPlaying: data['is_playing'] == true,
      hasActiveTrack: data['has_active_track'] == true ||
          (rawTitle != null && rawTitle.isNotEmpty),
      trackId:
          (rawTrackId != null && rawTrackId.isNotEmpty) ? rawTrackId : null,
      title: (rawTitle != null && rawTitle.isNotEmpty) ? rawTitle : null,
      artist: (rawArtist != null && rawArtist.isNotEmpty) ? rawArtist : null,
      album: (rawAlbum != null && rawAlbum.isNotEmpty) ? rawAlbum : null,
      albumArtUrl:
          (rawArt != null && rawArt.startsWith('https://')) ? rawArt : null,
      progressMs: safeProgress,
      durationMs: safeDuration,
      shuffleState: data['shuffle_state'] == true,
      repeatState: safeRepeat,
      volumePercent:
          _safeInt(data['volume_percent'], fallback: 50).clamp(0, 100),
      deviceName:
          (rawDevice != null && rawDevice.isNotEmpty) ? rawDevice : null,
      isLiked: data['is_liked'] is bool ? data['is_liked'] as bool : null,
      queue: rawQueue
          .map(_safeMap)
          .whereType<Map<String, dynamic>>()
          .map(SpotifyQueueItem.fromMap)
          .toList(),
      lyrics: SpotifyLyrics.fromMap(rawLyrics),
      setupHint: data['setup_hint']?.toString(),
    );
  }
}

/// Estado de un interruptor rápido (Wi-Fi, Bluetooth, Luz Nocturna) del Centro de Control.
class QuickToggleState {
  final bool available;
  final bool enabled;
  final String? subtitle;

  const QuickToggleState({
    required this.available,
    required this.enabled,
    this.subtitle,
  });

  QuickToggleState copyWith({
    bool? available,
    bool? enabled,
    String? subtitle,
    bool clearSubtitle = false,
  }) {
    return QuickToggleState(
      available: available ?? this.available,
      enabled: enabled ?? this.enabled,
      subtitle: clearSubtitle ? null : (subtitle ?? this.subtitle),
    );
  }

  factory QuickToggleState.fromMap(
    Map<String, dynamic>? map, {
    String? subtitleKey,
  }) {
    if (map == null) {
      return const QuickToggleState(available: false, enabled: false);
    }
    final rawSub =
        subtitleKey != null ? map[subtitleKey]?.toString().trim() : null;
    return QuickToggleState(
      available: map['available'] == true,
      enabled: map['enabled'] == true,
      subtitle: (rawSub != null && rawSub.isNotEmpty) ? rawSub : null,
    );
  }
}

/// Estado del brillo de pantalla (WMI portátil o DDC/CI monitor de sobremesa).
class QuickBrightnessState {
  final bool available;
  final int level;
  final String? method;

  const QuickBrightnessState({
    required this.available,
    required this.level,
    this.method,
  });

  QuickBrightnessState copyWith({
    bool? available,
    int? level,
    String? method,
  }) {
    return QuickBrightnessState(
      available: available ?? this.available,
      level: (level ?? this.level).clamp(0, 100),
      method: method ?? this.method,
    );
  }

  factory QuickBrightnessState.fromMap(Map<String, dynamic>? map) {
    if (map == null) {
      return const QuickBrightnessState(available: false, level: 100);
    }
    final rawMethod = map['method']?.toString().trim();
    return QuickBrightnessState(
      available: map['available'] == true,
      level: _safeInt(map['level'], fallback: 100).clamp(0, 100),
      method: (rawMethod != null && rawMethod.isNotEmpty) ? rawMethod : null,
    );
  }
}

/// Instantánea completa del Centro de Control estilo `Win + A` (`QUICK_SETTINGS_STATUS`).
class QuickSettingsSnapshot {
  final QuickToggleState bluetooth;
  final QuickToggleState wifi;
  final QuickBrightnessState brightness;
  final QuickToggleState nightLight;
  final bool volumeMuted;
  final int volumePercent;
  final String? outputDevice;

  const QuickSettingsSnapshot({
    required this.bluetooth,
    required this.wifi,
    required this.brightness,
    required this.nightLight,
    required this.volumeMuted,
    required this.volumePercent,
    this.outputDevice,
  });

  static const Set<String> allowedSettings = {
    'bluetooth',
    'wifi',
    'brightness',
    'night_light',
  };

  QuickSettingsSnapshot copyWith({
    QuickToggleState? bluetooth,
    QuickToggleState? wifi,
    QuickBrightnessState? brightness,
    QuickToggleState? nightLight,
    bool? volumeMuted,
    int? volumePercent,
    String? outputDevice,
  }) {
    return QuickSettingsSnapshot(
      bluetooth: bluetooth ?? this.bluetooth,
      wifi: wifi ?? this.wifi,
      brightness: brightness ?? this.brightness,
      nightLight: nightLight ?? this.nightLight,
      volumeMuted: volumeMuted ?? this.volumeMuted,
      volumePercent: (volumePercent ?? this.volumePercent).clamp(0, 100),
      outputDevice: outputDevice ?? this.outputDevice,
    );
  }

  factory QuickSettingsSnapshot.fromJson(Map<String, dynamic> data) =>
      QuickSettingsSnapshot.fromMap(data);

  factory QuickSettingsSnapshot.fromMap(Map<String, dynamic> data) {
    final rawOutput = data['output_device']?.toString().trim();
    return QuickSettingsSnapshot(
      bluetooth: QuickToggleState.fromMap(_safeMap(data['bluetooth'])),
      wifi:
          QuickToggleState.fromMap(_safeMap(data['wifi']), subtitleKey: 'ssid'),
      brightness: QuickBrightnessState.fromMap(_safeMap(data['brightness'])),
      nightLight: QuickToggleState.fromMap(_safeMap(data['night_light'])),
      volumeMuted: data['volume_muted'] == true,
      volumePercent:
          _safeInt(data['volume_percent'], fallback: 50).clamp(0, 100),
      outputDevice:
          (rawOutput != null && rawOutput.isNotEmpty) ? rawOutput : null,
    );
  }
}

/// Evento push autenticado de notificación nativa de Windows (`type: "PC_NOTIFICATION"`).
class PcNotificationEvent {
  static const int maxAppNameLength = 80;
  static const int maxTitleLength = 160;
  static const int maxBodyLength = 500;

  final String id;
  final String appName;
  final String title;
  final String body;
  final int timestamp;

  const PcNotificationEvent({
    required this.id,
    required this.appName,
    required this.title,
    required this.body,
    required this.timestamp,
  });

  bool get hasContent => title.isNotEmpty || body.isNotEmpty;

  DateTime get receivedAt =>
      DateTime.fromMillisecondsSinceEpoch(timestamp * 1000, isUtc: true)
          .toLocal();

  static String sanitizeField(
    Object? raw, {
    required int maxLength,
    bool allowNewlines = false,
  }) {
    if (raw == null || maxLength <= 0) return '';
    final normalized = raw
        .toString()
        .replaceAll('\ufeff', '')
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n');
    final buf = StringBuffer();
    for (final rune in normalized.runes) {
      if (rune == 0x0A) {
        buf.write(allowNewlines ? '\n' : ' ');
        continue;
      }
      if (rune == 0x09) {
        buf.write(' ');
        continue;
      }
      if (rune < 0x20 || rune == 0x7F || (rune >= 0x80 && rune <= 0x9F)) {
        continue;
      }
      buf.writeCharCode(rune);
    }

    var text = buf.toString();
    if (allowNewlines) {
      final lines = text
          .split('\n')
          .map((line) => line.replaceAll(RegExp(r'[ ]+'), ' ').trim())
          .toList();
      text = lines.join('\n').trim().replaceAll(RegExp(r'\n{3,}'), '\n\n');
    } else {
      text = text.replaceAll(RegExp(r'[ ]+'), ' ').trim();
    }

    if (text.length <= maxLength) return text;
    if (maxLength == 1) return text.substring(0, 1);
    return '${text.substring(0, maxLength - 1).trimRight()}…';
  }

  factory PcNotificationEvent.fromMap(Map<String, dynamic> map) {
    final rawId = map['id'];
    final cleanId = sanitizeField(
      rawId ?? DateTime.now().microsecondsSinceEpoch.toString(),
      maxLength: 64,
    );
    final cleanApp = sanitizeField(
      map['app_name'] ?? map['appName'] ?? 'Windows',
      maxLength: maxAppNameLength,
    );
    final cleanTitle = sanitizeField(
      map['title'],
      maxLength: maxTitleLength,
    );
    final cleanBody = sanitizeField(
      map['body'],
      maxLength: maxBodyLength,
      allowNewlines: true,
    );
    final fallbackTs = DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000;
    final rawTs = _safeInt(map['timestamp'], fallback: fallbackTs);

    return PcNotificationEvent(
      id: cleanId.isEmpty ? '$fallbackTs' : cleanId,
      appName: cleanApp.isEmpty ? 'Windows' : cleanApp,
      title: cleanTitle,
      body: cleanBody,
      timestamp: rawTs > 0 ? rawTs : fallbackTs,
    );
  }

  Map<String, dynamic> toMap() => {
        'type': 'PC_NOTIFICATION',
        'id': id,
        'app_name': appName,
        'title': title,
        'body': body,
        'timestamp': timestamp,
      };
}
