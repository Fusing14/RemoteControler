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

  bool get hasPendingMove =>
      _pendingDx.round() != 0 || _pendingDy.round() != 0;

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
    while (_queue.isNotEmpty && (nowMs - _queue.first.timestampMs) > maxChunkAgeMs) {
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
      uptimeSeconds: ((data['uptime_seconds'] as num?)?.toInt() ?? 0)
          .clamp(0, 1000000000),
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

  static const DiscordIncomingCall inactive = DiscordIncomingCall(active: false);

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

/// Instantánea completa de estado del controlador de Discord (`DISCORD_STATUS`).
class DiscordStatusSnapshot {
  final bool discordRunning;
  final bool rpcConnected;
  final bool rpcConfigured;
  final bool muted;
  final bool deafened;
  final bool inVoiceChannel;
  final String? channelName;
  final String? channelId;
  final List<DiscordParticipant> participants;
  final DiscordIncomingCall incomingCall;
  final String? setupHint;

  const DiscordStatusSnapshot({
    required this.discordRunning,
    required this.rpcConnected,
    required this.rpcConfigured,
    required this.muted,
    required this.deafened,
    required this.inVoiceChannel,
    this.channelName,
    this.channelId,
    required this.participants,
    required this.incomingCall,
    this.setupHint,
  });

  DiscordStatusSnapshot copyWith({
    bool? discordRunning,
    bool? rpcConnected,
    bool? rpcConfigured,
    bool? muted,
    bool? deafened,
    bool? inVoiceChannel,
    String? channelName,
    bool clearChannelName = false,
    String? channelId,
    bool clearChannelId = false,
    List<DiscordParticipant>? participants,
    DiscordIncomingCall? incomingCall,
    String? setupHint,
    bool clearSetupHint = false,
  }) {
    return DiscordStatusSnapshot(
      discordRunning: discordRunning ?? this.discordRunning,
      rpcConnected: rpcConnected ?? this.rpcConnected,
      rpcConfigured: rpcConfigured ?? this.rpcConfigured,
      muted: muted ?? this.muted,
      deafened: deafened ?? this.deafened,
      inVoiceChannel: inVoiceChannel ?? this.inVoiceChannel,
      channelName:
          clearChannelName ? null : (channelName ?? this.channelName),
      channelId: clearChannelId ? null : (channelId ?? this.channelId),
      participants: participants ?? this.participants,
      incomingCall: incomingCall ?? this.incomingCall,
      setupHint: clearSetupHint ? null : (setupHint ?? this.setupHint),
    );
  }

  static const Set<String> allowedActions = {
    'toggle_mute',
    'toggle_deaf',
    'disconnect',
    'accept_call',
    'reject_call',
  };

  factory DiscordStatusSnapshot.fromMap(Map<String, dynamic> data) {
    final rawList = data['participants'] as List<dynamic>? ?? const [];
    final rawIncoming = data['incoming_call'] as Map<String, dynamic>?;
    return DiscordStatusSnapshot(
      discordRunning: data['discord_running'] == true,
      rpcConnected: data['rpc_connected'] == true,
      rpcConfigured: data['rpc_configured'] == true,
      muted: data['mute'] == true,
      deafened: data['deaf'] == true,
      inVoiceChannel: data['in_voice_channel'] == true,
      channelName: data['channel_name']?.toString(),
      channelId: data['channel_id']?.toString(),
      participants: rawList
          .whereType<Map<String, dynamic>>()
          .map(DiscordParticipant.fromMap)
          .toList(),
      incomingCall: DiscordIncomingCall.fromMap(rawIncoming),
      setupHint: data['setup_hint']?.toString(),
    );
  }
}
