/// Cliente de transporte WebSocket para RemoteControler Mobile.
/// Gestiona la conexión en tiempo real hacia la IP de Tailscale del Host.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../protocol/envelope_builder.dart';
import '../protocol/remote_models.dart';
import 'certificate_pinning.dart';

class NetworkConnectionException implements Exception {
  final String message;
  const NetworkConnectionException(this.message);

  @override
  String toString() => 'NetworkConnectionException: $message';
}

class HostRejectedError implements Exception {
  final String message;
  final String? errorCode;
  const HostRejectedError(this.message, {this.errorCode});

  @override
  String toString() => 'HostRejectedError: $message (código: $errorCode)';
}

/// Estado de la conexión del cliente con el daemon.
enum DeckConnectionState {
  disconnected,
  connecting,
  connected,
  reconnecting,
}

/// Conector WebSocket inyectable para pruebas unitarias deterministas manteniendo HttpClient con pinning TLS.
typedef WebSocketChannelConnector = Future<WebSocketChannel> Function(
  Uri uri,
  HttpClient pinnedClient,
  Duration timeout,
);

class RemoteControlClient {
  static const List<int> defaultFallbackPorts = <int>[8444, 8445, 8446, 8447];

  final String hostEndpoint; // Ej: "100.85.12.34:8443" o "127.0.0.1:8443"
  final EnvelopeBuilder envelopeBuilder;
  final bool allowLoopback;
  final String? pinnedCertFingerprint;
  final List<int> fallbackPorts;
  final Duration primaryConnectTimeout;
  final Duration fallbackConnectTimeout;
  final void Function(String activeEndpoint)? onActiveEndpointChanged;
  final WebSocketChannelConnector? _webSocketConnector;

  late String _activeEndpoint;
  WebSocketChannel? _channel;
  HttpClient? _pinnedHttpClient;
  StreamSubscription? _subscription;
  Timer? _heartbeatTimer;
  Timer? _reconnectTimer;
  DateTime? _lastPingSentAt;
  int _missedPongs = 0;
  int _lastLatencyMs = 0;
  String? _lastConnectionError;
  bool _requiresRepair = false;

  DeckConnectionState _state = DeckConnectionState.disconnected;
  final StreamController<DeckConnectionState> _stateController =
      StreamController<DeckConnectionState>.broadcast();
  final StreamController<PcNotificationEvent> _notificationController =
      StreamController<PcNotificationEvent>.broadcast();

  final Map<String, List<Completer<Map<String, dynamic>>>>
      _pendingCommandCompleters = {};
  final List<Completer<Map<String, dynamic>>> _fifoPendingCompleters = [];

  int _reconnectAttempts = 0;
  bool _isDisposed = false;
  final Set<String> _streamPacketsInFlight = <String>{};

  RemoteControlClient({
    required this.hostEndpoint,
    required this.envelopeBuilder,
    this.allowLoopback = false,
    this.pinnedCertFingerprint,
    this.fallbackPorts = defaultFallbackPorts,
    this.primaryConnectTimeout = const Duration(seconds: 6),
    this.fallbackConnectTimeout = const Duration(seconds: 3),
    this.onActiveEndpointChanged,
    WebSocketChannelConnector? webSocketConnector,
  }) : _webSocketConnector = webSocketConnector {
    _validateEndpoint(hostEndpoint);
    _activeEndpoint = _normalizeEndpoint(hostEndpoint);
  }

  Stream<DeckConnectionState> get stateStream => _stateController.stream;
  Stream<PcNotificationEvent> get notificationStream =>
      _notificationController.stream;
  DeckConnectionState get state => _state;
  // Identidad opaca del canal para invalidar operaciones al reconectar.
  Object? get sessionIdentity => _channel;
  bool get isConnected => _state == DeckConnectionState.connected;
  int get lastLatencyMs => _lastLatencyMs;
  String? get lastConnectionError => _lastConnectionError;
  bool get requiresRepair => _requiresRepair;
  String get activeEndpoint => _activeEndpoint;

  static String _normalizeEndpoint(String endpoint) {
    return endpoint
        .trim()
        .replaceAll(RegExp(r'^(https?|wss?)://'), '')
        .replaceAll(RegExp(r'/+$'), '');
  }

  /// Genera la lista ordenada y deduplicada de endpoints candidatos sobre el mismo host Zero-Trust:
  /// último endpoint funcional (si coincide el host) → endpoint principal (`8443`) → respaldo (`8444..8447`).
  static List<String> buildCandidateEndpoints(
    String primaryEndpoint, {
    String? lastWorkingEndpoint,
    List<int> fallbackPorts = defaultFallbackPorts,
  }) {
    final cleanPrimary = _normalizeEndpoint(primaryEndpoint);
    final parts = cleanPrimary.split(':');
    final host = parts.first.trim();
    final primaryPort = parts.length > 1 ? int.tryParse(parts[1].trim()) : null;

    final candidates = <String>[];
    void addUnique(String ep) {
      final clean = _normalizeEndpoint(ep);
      if (clean.isNotEmpty && !candidates.contains(clean)) {
        candidates.add(clean);
      }
    }

    if (lastWorkingEndpoint != null && lastWorkingEndpoint.trim().isNotEmpty) {
      final cleanLast = _normalizeEndpoint(lastWorkingEndpoint);
      final lastHost = cleanLast.split(':').first.trim();
      if (lastHost == host) {
        addUnique(cleanLast);
      }
    }

    if (primaryPort != null) {
      addUnique('$host:$primaryPort');
    } else {
      addUnique(cleanPrimary);
    }

    for (final port in fallbackPorts) {
      if (port >= 1024 && port <= 65535) {
        addUnique('$host:$port');
      }
    }
    return candidates;
  }

  /// Construye el URI WebSocket seguro (`wss://`) para el endpoint activo (o uno específico).
  Uri buildWebSocketUri([String? endpointOverride]) {
    final clean = _normalizeEndpoint(endpointOverride ?? _activeEndpoint);
    return Uri.parse('wss://$clean/ws/control');
  }

  /// Devuelve los URIs `wss://` candidatos (principal + puertos de respaldo `8444..8447`) sobre el mismo host.
  List<Uri> buildCandidateWebSocketUris() {
    return buildCandidateEndpoints(
      hostEndpoint,
      lastWorkingEndpoint: _activeEndpoint,
      fallbackPorts: fallbackPorts,
    ).map(buildWebSocketUri).toList(growable: false);
  }

  Future<WebSocketChannel> _openWebSocketChannel(
    Uri uri,
    HttpClient pinnedClient,
    Duration timeout,
  ) async {
    final customConnector = _webSocketConnector;
    if (customConnector != null) {
      return customConnector(uri, pinnedClient, timeout);
    }
    final socket = await WebSocket.connect(
      uri.toString(),
      customClient: pinnedClient,
    ).timeout(timeout);
    return IOWebSocketChannel(socket);
  }

  /// Verifica un certificado DER contra el fingerprint anclado de este cliente (TOFU / Pinning).
  bool verifyServerCertificateDer(List<int> derBytes) {
    return CertificatePinningVerifier.verifyCertificateDer(
      Uint8List.fromList(derBytes),
      pinnedCertFingerprint,
    );
  }

  /// Valida que el hostEndpoint apunte exclusivamente a la red Tailscale o localhost en modo dev.
  void _validateEndpoint(String endpoint) {
    final clean = endpoint
        .trim()
        .replaceAll('http://', '')
        .replaceAll('https://', '')
        .replaceAll('ws://', '')
        .replaceAll('wss://', '');
    final parts = clean.split(':');
    final ip = parts[0];

    // Verificar si es IP de Tailscale (100.64.0.0 a 100.127.255.255)
    final isTailscale = _isTailscaleIp(ip);
    final isLoopback = ip == '127.0.0.1' || ip == 'localhost';

    if (isTailscale) return;
    if (allowLoopback && isLoopback) return;

    throw NetworkConnectionException(
      'Política Zero-Trust violada: El endpoint "$endpoint" no pertenece a Tailscale (100.64.0.0/10).',
    );
  }

  static bool _isTailscaleIp(String ip) {
    final parts = ip.split('.');
    if (parts.length != 4) return false;
    final b0 = int.tryParse(parts[0]);
    final b1 = int.tryParse(parts[1]);
    if (b0 == null || b1 == null) return false;
    // 100.64.0.0/10 significa primer byte = 100 y segundo byte entre 64 y 127
    return b0 == 100 && b1 >= 64 && b1 <= 127;
  }

  /// Establece la conexión WebSocket segura (wss://) con Certificate Pinning SHA-256
  /// y auto-descubrimiento transparente en puertos de respaldo (`8444..8447`) ante
  /// `Connection refused` o timeout corto, manteniendo intactos el pinning TLS y Ed25519.
  Future<void> connect() async {
    if (_isDisposed) return;

    if (!CertificatePinningVerifier.hasValidFingerprint(
        pinnedCertFingerprint)) {
      _requiresRepair = true;
      _lastConnectionError =
          'Falta la huella TLS del Host. Vuelve a vincular este ordenador escaneando el código QR.';
      _setState(DeckConnectionState.disconnected);
      return;
    }

    _requiresRepair = false;
    _lastConnectionError = null;
    _setState(DeckConnectionState.connecting);

    final staleClient = _pinnedHttpClient;
    _pinnedHttpClient = null;
    staleClient?.close(force: true);

    final candidates = buildCandidateEndpoints(
      hostEndpoint,
      lastWorkingEndpoint: _activeEndpoint,
      fallbackPorts: fallbackPorts,
    );

    Object? lastTransportError;

    for (var i = 0; i < candidates.length; i++) {
      if (_isDisposed) return;

      final candidateEndpoint = candidates[i];
      _validateEndpoint(candidateEndpoint);
      final wsUrl = buildWebSocketUri(candidateEndpoint);
      final attemptTimeout =
          i == 0 ? primaryConnectTimeout : fallbackConnectTimeout;

      HttpClient? pinnedClient;
      try {
        pinnedClient = CertificatePinningVerifier.createPinnedHttpClient(
          pinnedFingerprint: pinnedCertFingerprint,
          connectionTimeout: attemptTimeout,
        );
        _pinnedHttpClient = pinnedClient;

        final channel = await _openWebSocketChannel(
          wsUrl,
          pinnedClient,
          attemptTimeout,
        );
        _channel = channel;

        if (_isDisposed || _channel != channel) {
          try {
            await channel.sink.close();
          } catch (_) {}
          pinnedClient.close(force: true);
          return;
        }

        final previousEndpoint = _activeEndpoint;
        _activeEndpoint = candidateEndpoint;
        if (previousEndpoint != candidateEndpoint) {
          onActiveEndpointChanged?.call(candidateEndpoint);
        }

        _setState(DeckConnectionState.connected);
        _lastConnectionError = null;
        _reconnectAttempts = 0;
        _missedPongs = 0;
        _reconnectTimer?.cancel();
        _reconnectTimer = null;

        _subscription = channel.stream.listen(
          _onMessageReceived,
          onError: _onConnectionError,
          onDone: _onConnectionClosed,
          cancelOnError: true,
        );

        _startHeartbeat();
        return;
      } on HandshakeException {
        _lastConnectionError =
            'Certificado TLS del Host rechazado (Pinning SHA-256). Re-vincula el PC con un nuevo QR si el certificado cambió.';
        pinnedClient?.close(force: true);
        if (_pinnedHttpClient == pinnedClient) {
          _pinnedHttpClient = null;
        }
        if (!_isDisposed) {
          _scheduleReconnect();
        }
        return;
      } on TlsException {
        _lastConnectionError =
            'Error de negociación TLS segura (wss://). Comprueba que el Host esté actualizado y re-vincula con QR si es necesario.';
        pinnedClient?.close(force: true);
        if (_pinnedHttpClient == pinnedClient) {
          _pinnedHttpClient = null;
        }
        if (!_isDisposed) {
          _scheduleReconnect();
        }
        return;
      } on SocketException catch (e) {
        lastTransportError = e;
        pinnedClient?.close(force: true);
        if (_pinnedHttpClient == pinnedClient) {
          _pinnedHttpClient = null;
        }
        continue;
      } on TimeoutException catch (e) {
        lastTransportError = e;
        pinnedClient?.close(force: true);
        if (_pinnedHttpClient == pinnedClient) {
          _pinnedHttpClient = null;
        }
        continue;
      } catch (e) {
        lastTransportError = e;
        pinnedClient?.close(force: true);
        if (_pinnedHttpClient == pinnedClient) {
          _pinnedHttpClient = null;
        }
        break;
      }
    }

    _lastConnectionError =
        'Error conectando por wss:// con el Host: ${lastTransportError ?? "sin respuesta en puertos 8443-8447"}';
    if (!_isDisposed) {
      _scheduleReconnect();
    }
  }

  /// Reconecta de inmediato si la sesión no está conectada o se perdió por cambio de ciclo de vida.
  Future<void> ensureConnected() async {
    if (_isDisposed) return;
    if (_state == DeckConnectionState.connected ||
        _state == DeckConnectionState.connecting) {
      return;
    }
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    await connect();
  }

  void _onMessageReceived(dynamic data) {
    processIncomingMessage(data);
  }

  /// Procesa una trama JSON entrante del túnel `wss://` (respuestas, heartbeats y push de notificaciones).
  void processIncomingMessage(dynamic data) {
    try {
      _missedPongs = 0;
      final jsonMap = json.decode(data as String) as Map<String, dynamic>;

      if (jsonMap['type'] == 'PONG') {
        if (_lastPingSentAt != null) {
          _lastLatencyMs =
              DateTime.now().difference(_lastPingSentAt!).inMilliseconds;
        }
        return;
      }

      if (jsonMap['type'] == 'PC_NOTIFICATION') {
        final event = PcNotificationEvent.fromMap(jsonMap);
        if (event.hasContent && !_notificationController.isClosed) {
          _notificationController.add(event);
        }
        return;
      }

      // Los paquetes de streaming/entrada continua no deben resolver completers de otros comandos
      final cmdId = jsonMap['command_id'] as String?;
      if (cmdId == 'MIC_AUDIO_CHUNK' ||
          cmdId == 'MOUSE_MOVE_RELATIVE' ||
          cmdId == 'MOUSE_SCROLL') {
        return;
      }

      if (cmdId != null) {
        final list = _pendingCommandCompleters[cmdId];
        if (list != null && list.isNotEmpty) {
          final completer = list.removeAt(0);
          if (list.isEmpty) {
            _pendingCommandCompleters.remove(cmdId);
          }
          _fifoPendingCompleters.remove(completer);
          if (!completer.isCompleted) {
            completer.complete(jsonMap);
          }
        }
        return;
      }

      // Respuestas sin command_id (ej. RATE_LIMITED / INVALID_ENVELOPE): resolver en orden FIFO
      while (_fifoPendingCompleters.isNotEmpty) {
        final completer = _fifoPendingCompleters.removeAt(0);
        for (final entry in _pendingCommandCompleters.entries.toList()) {
          entry.value.remove(completer);
          if (entry.value.isEmpty) {
            _pendingCommandCompleters.remove(entry.key);
          }
        }
        if (!completer.isCompleted) {
          completer.complete(jsonMap);
          break;
        }
      }
    } catch (_) {
      // Ignorar mensajes no conformes
    }
  }

  void _onConnectionError(dynamic error) {
    _cleanupConnection();
    _scheduleReconnect();
  }

  void _onConnectionClosed() {
    _cleanupConnection();
    _scheduleReconnect();
  }

  void _cleanupConnection() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _subscription?.cancel();
    _subscription = null;
    final oldChannel = _channel;
    _channel = null;
    if (oldChannel != null) {
      try {
        oldChannel.sink.close();
      } catch (_) {}
    }
    final oldHttpClient = _pinnedHttpClient;
    _pinnedHttpClient = null;
    if (oldHttpClient != null) {
      try {
        oldHttpClient.close(force: true);
      } catch (_) {}
    }

    for (final list in _pendingCommandCompleters.values) {
      for (final completer in list) {
        if (!completer.isCompleted) {
          completer.completeError(
            const NetworkConnectionException(
                'Conexión cerrada durante la espera de respuesta.'),
          );
        }
      }
    }
    _pendingCommandCompleters.clear();

    for (final completer in _fifoPendingCompleters) {
      if (!completer.isCompleted) {
        completer.completeError(
          const NetworkConnectionException(
              'Conexión cerrada durante la espera de respuesta.'),
        );
      }
    }
    _fifoPendingCompleters.clear();
  }

  void _scheduleReconnect() {
    if (_isDisposed) return;
    _setState(DeckConnectionState.reconnecting);

    _reconnectAttempts++;
    // Backoff resiliente: 1s, 2s, 3s, máx 5s
    final delaySeconds = min(5, max(1, _reconnectAttempts));

    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(Duration(seconds: delaySeconds), () {
      if (!_isDisposed && _state == DeckConnectionState.reconnecting) {
        connect();
      }
    });
  }

  void _startHeartbeat() {
    _heartbeatTimer?.cancel();
    _missedPongs = 0;
    _heartbeatTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (_state == DeckConnectionState.connected && _channel != null) {
        if (_missedPongs >= 2) {
          // Socket medio abierto detectado tras suspensión del PC o pérdida silenciosa de red
          _lastConnectionError =
              'Conexión sin respuesta (heartbeat agotado). Reconectando...';
          _onConnectionClosed();
          return;
        }
        try {
          _missedPongs++;
          _lastPingSentAt = DateTime.now();
          _channel!.sink.add('{"type":"PING"}');
        } catch (_) {
          _onConnectionClosed();
        }
      }
    });
  }

  /// Envía un comando firmado y espera la confirmación (ExecutionResult) del Host.
  Future<Map<String, dynamic>> sendCommand({
    required String commandId,
    required Map<String, dynamic> payload,
    bool Function()? sessionValid,
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final originalChannel = _channel;
    if (_state != DeckConnectionState.connected || _channel == null) {
      throw const NetworkConnectionException(
          'No hay conexión activa con el Host.');
    }

    final envelopeJson = await envelopeBuilder.buildSignedEnvelopeJson(
      commandId: commandId,
      payload: payload,
    );

    if (!identical(originalChannel, _channel) ||
        sessionValid?.call() == false) {
      throw const NetworkConnectionException(
          'La sesión de control ha cambiado.');
    }
    final completer = Completer<Map<String, dynamic>>();
    _pendingCommandCompleters.putIfAbsent(commandId, () => []).add(completer);
    _fifoPendingCompleters.add(completer);

    try {
      final channel = _channel;
      if (_state != DeckConnectionState.connected || channel == null) {
        throw const NetworkConnectionException(
            'No hay conexión activa con el Host.');
      }
      channel.sink.add(envelopeJson);

      return await completer.future.timeout(
        timeout,
        onTimeout: () {
          throw const NetworkConnectionException(
              'Timeout esperando respuesta del Host.');
        },
      );
    } finally {
      final list = _pendingCommandCompleters[commandId];
      if (list != null) {
        list.remove(completer);
        if (list.isEmpty) {
          _pendingCommandCompleters.remove(commandId);
        }
      }
      _fifoPendingCompleters.remove(completer);
    }
  }

  /// Envía una interacción de ratón (clic, doble clic, clic derecho o movimiento)
  /// con coordenadas normalizadas en el rango [0.0, 1.0].
  Future<Map<String, dynamic>> sendMouseClick({
    required double x,
    required double y,
    required String button,
    int? monitorIndex,
    Duration timeout = const Duration(seconds: 4),
  }) async {
    return await sendCommand(
      commandId: 'MOUSE_CLICK',
      payload: {
        'x': x.clamp(0.0, 1.0),
        'y': y.clamp(0.0, 1.0),
        'button': button,
        if (monitorIndex != null) 'monitor_index': monitorIndex,
      },
      timeout: timeout,
    );
  }

  /// Envía la instrucción multimedia de siguiente pista (MEDIA_NEXT).
  Future<void> mediaNext() async =>
      await sendCommand(commandId: 'MEDIA_NEXT', payload: {});

  /// Envía la instrucción multimedia de pista anterior (MEDIA_PREVIOUS).
  Future<void> mediaPrevious() async =>
      await sendCommand(commandId: 'MEDIA_PREVIOUS', payload: {});

  /// Envía la instrucción multimedia de reproducir o pausar (MEDIA / PLAY_PAUSE).
  Future<void> mediaPlayPause() async =>
      await sendCommand(commandId: 'MEDIA', payload: {'action': 'PLAY_PAUSE'});

  /// Abre una URL validada (http/https) en el navegador del PC.
  Future<Map<String, dynamic>> openUrl(String url) async =>
      await sendCommand(commandId: 'OPEN_URL', payload: {'url': url});

  /// Obtiene el volumen maestro y las sesiones activas de audio del PC.
  Future<Map<String, dynamic>> getAudioSessions() async => await sendCommand(
        commandId: 'AUDIO_SESSIONS_LIST',
        payload: {},
        timeout: const Duration(seconds: 8),
      );

  /// Ajusta volumen [0.0..1.0] y/o silencio (mute) de una app o del volumen maestro.
  Future<Map<String, dynamic>> setAudioSessionVolume({
    int? pid,
    String? name,
    bool isMaster = false,
    double? volume,
    bool? mute,
  }) async {
    return await sendCommand(
      commandId: 'AUDIO_SESSION_SET_VOLUME',
      payload: {
        if (pid != null) 'pid': pid,
        if (name != null && name.isNotEmpty) 'name': name,
        'is_master': isMaster,
        if (volume != null) 'volume': volume.clamp(0.0, 1.0),
        if (mute != null) 'mute': mute,
      },
      timeout: const Duration(seconds: 4),
    );
  }

  /// Envía desplazamiento relativo del ratón (Trackpad) y clic opcional en la posición actual.
  Future<void> sendMouseMoveRelative({
    int dx = 0,
    int dy = 0,
    String? button,
  }) async {
    final safeDx = dx.clamp(-500, 500);
    final safeDy = dy.clamp(-500, 500);
    final hasButton = button != null && button.isNotEmpty;
    if (safeDx == 0 && safeDy == 0 && !hasButton) {
      return;
    }
    await sendStreamPacket(
      commandId: 'MOUSE_MOVE_RELATIVE',
      payload: {
        'dx': safeDx,
        'dy': safeDy,
        if (hasButton) 'button': button,
      },
      // Los clics nunca se descartan; los micro-movimientos sí evitan apilar firmas concurrentes
      dropIfInFlight: !hasButton,
    );
  }

  /// Envía desplazamiento de rueda de ratón (Trackpad) en modo fluido sin bloquear.
  Future<void> sendMouseScroll({
    int deltaY = 0,
    int deltaX = 0,
  }) async {
    final safeY = deltaY.clamp(-2400, 2400);
    final safeX = deltaX.clamp(-2400, 2400);
    if (safeY == 0 && safeX == 0) {
      return;
    }
    await sendStreamPacket(
      commandId: 'MOUSE_SCROLL',
      payload: {
        'delta_y': safeY,
        'delta_x': safeX,
      },
      dropIfInFlight: true,
    );
  }

  /// Escribe texto Unicode remoto en el PC (hasta 256 caracteres).
  Future<Map<String, dynamic>> sendKeyboardType(String text) async =>
      await sendCommand(
        commandId: 'KEYBOARD_TYPE',
        payload: {'text': text},
      );

  /// Envía una tecla especial o atajo permitido de la lista blanca.
  Future<Map<String, dynamic>> sendKeyboardKey(String key) async =>
      await sendCommand(
        commandId: 'KEYBOARD_KEY',
        payload: {'key': key},
      );

  /// Obtiene instantánea de métricas del PC (CPU, RAM, GPU, Disco, Red, Uptime).
  Future<Map<String, dynamic>> getSystemStats() async => await sendCommand(
        commandId: 'SYSTEM_STATS',
        payload: {},
        timeout: const Duration(seconds: 6),
      );

  /// Obtiene el estado en tiempo real de Discord (voz, participantes, llamada entrante).
  Future<Map<String, dynamic>> getDiscordStatus() async => await sendCommand(
        commandId: 'DISCORD_STATUS',
        payload: {},
        timeout: const Duration(seconds: 5),
      );

  /// Ejecuta una acción validada de Discord ('toggle_mute', 'toggle_deaf', 'disconnect',
  /// 'accept_call', 'reject_call', 'toggle_stream', 'focus_discord', 'set_stream_config',
  /// 'toggle_noise_suppression', 'toggle_echo_cancellation').
  Future<Map<String, dynamic>> sendDiscordAction(
    String action, {
    String? channelId,
    int? targetPid,
    String? windowTitle,
    String? streamHotkey,
    String? preferredQuality,
    int? preferredFps,
    bool? streamAudio,
  }) async =>
      await sendCommand(
        commandId: 'DISCORD_ACTION',
        payload: {
          'action': action,
          if (channelId != null && channelId.isNotEmpty)
            'channel_id': channelId,
          if (targetPid != null && targetPid > 0) 'target_pid': targetPid,
          if (windowTitle != null && windowTitle.trim().isNotEmpty)
            'window_title': windowTitle.trim(),
          if (streamHotkey != null && streamHotkey.trim().isNotEmpty)
            'stream_hotkey': streamHotkey.trim(),
          if (preferredQuality != null && preferredQuality.trim().isNotEmpty)
            'preferred_quality': preferredQuality.trim(),
          if (preferredFps != null) 'preferred_fps': preferredFps,
          if (streamAudio != null) 'stream_audio': streamAudio,
        },
        timeout: const Duration(seconds: 5),
      );

  /// Obtiene el estado completo de Spotify (pista actual, carátula, cola y letra cacheada).
  Future<Map<String, dynamic>> getSpotifyStatus(
          {bool Function()? lyricsVisible}) async =>
      await sendCommand(
        commandId: 'SPOTIFY_STATUS',
        sessionValid: lyricsVisible,
        payload: {if (lyricsVisible != null) 'include_lyrics': true},
        timeout: const Duration(seconds: 10),
      );

  /// Ejecuta una acción validada de Spotify ('play_pause', 'next', 'previous',
  /// 'toggle_shuffle', 'cycle_repeat', 'seek', 'set_volume', 'toggle_like').
  Future<Map<String, dynamic>> sendSpotifyAction(
    String action, {
    int? positionMs,
    int? volumePercent,
  }) async =>
      await sendCommand(
        commandId: 'SPOTIFY_ACTION',
        payload: {
          'action': action,
          if (positionMs != null)
            'position_ms': positionMs < 0 ? 0 : positionMs,
          if (volumePercent != null)
            'volume_percent': volumePercent.clamp(0, 100),
        },
        timeout: const Duration(seconds: 5),
      );

  /// Obtiene el estado real del Centro de Control (Win + A): Wi-Fi, Bluetooth, Brillo, Luz Nocturna y Audio.
  Future<Map<String, dynamic>> getQuickSettingsStatus() async =>
      await sendCommand(
        commandId: 'QUICK_SETTINGS_STATUS',
        payload: {},
        timeout: const Duration(seconds: 8),
      );

  /// Aplica un ajuste validado del Centro de Control ('bluetooth', 'wifi', 'brightness', 'night_light').
  Future<Map<String, dynamic>> setQuickSetting({
    required String setting,
    bool? enabled,
    int? value,
  }) async =>
      await sendCommand(
        commandId: 'QUICK_SETTINGS_SET',
        payload: {
          'setting': setting,
          if (enabled != null) 'enabled': enabled,
          if (value != null) 'value': value.clamp(0, 100),
        },
        timeout: const Duration(seconds: 8),
      );

  /// Transmite paquetes de streaming continuo (ej. puntero/scroll/micrófono PCM)
  /// en modo 'fire-and-forget' sin bloquear _activeCommandCompleter ni saturar el socket.
  Future<void> sendStreamPacket({
    required String commandId,
    required Map<String, dynamic> payload,
    bool dropIfInFlight = false,
    bool Function()? sessionValid,
  }) async {
    final original = _channel;
    if (_isDisposed ||
        _state != DeckConnectionState.connected ||
        _channel == null) {
      if (sessionValid != null)
        throw const NetworkConnectionException('Sesión de audio cerrada.');
      return;
    }
    if (dropIfInFlight && _streamPacketsInFlight.contains(commandId)) {
      return;
    }

    _streamPacketsInFlight.add(commandId);
    try {
      final envelopeJson = await envelopeBuilder.buildSignedEnvelopeJson(
        commandId: commandId,
        payload: payload,
      );
      final channel = _channel;
      if (_isDisposed ||
          _state != DeckConnectionState.connected ||
          channel == null) {
        if (sessionValid != null)
          throw const NetworkConnectionException('Sesión de audio cerrada.');
        return;
      }
      if (sessionValid != null &&
          (!identical(channel, original) || !sessionValid())) return;
      channel.sink.add(envelopeJson);
    } catch (_) {
      if (sessionValid != null) rethrow;
      // Ignorar caídas puntuales de paquetes de streaming sin colgar la UI ni provocar cierres en cascada
    } finally {
      _streamPacketsInFlight.remove(commandId);
    }
  }

  void _setState(DeckConnectionState newState) {
    if (_state != newState) {
      _state = newState;
      _stateController.add(newState);
    }
  }

  /// Cierra de forma ordenada los sockets y cancela temporizadores.
  Future<void> dispose() async {
    _isDisposed = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _cleanupConnection();
    _setState(DeckConnectionState.disconnected);
    await _stateController.close();
    await _notificationController.close();
  }
}
