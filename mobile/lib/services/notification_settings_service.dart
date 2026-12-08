/// Preferencias persistentes y gestor de cola FIFO para notificaciones del PC en tiempo real.
/// Puro Dart (sin dependencias de Flutter) para permitir pruebas unitarias deterministas.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import '../crypto/key_manager.dart';
import '../protocol/remote_models.dart';

/// Preferencias de notificaciones del PC persistidas en almacenamiento local seguro.
class NotificationSettings {
  static const int defaultStandardSeconds = 8;
  static const int minStandardSeconds = 4;
  static const int maxStandardSeconds = 15;

  static const int defaultQueuedSeconds = 5;
  static const int minQueuedSeconds = 3;
  static const int maxQueuedSeconds = 10;

  final bool enabled;
  final int standardDurationSeconds;
  final int queuedDurationSeconds;

  const NotificationSettings({
    this.enabled = true,
    this.standardDurationSeconds = defaultStandardSeconds,
    this.queuedDurationSeconds = defaultQueuedSeconds,
  });

  static const NotificationSettings defaultSettings = NotificationSettings();

  Duration get standardDuration => Duration(seconds: standardDurationSeconds);
  Duration get queuedDuration => Duration(seconds: queuedDurationSeconds);

  NotificationSettings copyWith({
    bool? enabled,
    int? standardDurationSeconds,
    int? queuedDurationSeconds,
  }) {
    return NotificationSettings(
      enabled: enabled ?? this.enabled,
      standardDurationSeconds:
          (standardDurationSeconds ?? this.standardDurationSeconds)
              .clamp(minStandardSeconds, maxStandardSeconds),
      queuedDurationSeconds:
          (queuedDurationSeconds ?? this.queuedDurationSeconds)
              .clamp(minQueuedSeconds, maxQueuedSeconds),
    );
  }

  Map<String, dynamic> toJson() => {
        'enabled': enabled,
        'standard_duration_seconds': standardDurationSeconds,
        'queued_duration_seconds': queuedDurationSeconds,
      };

  factory NotificationSettings.fromJson(Map<String, dynamic> json) {
    final rawEnabled = json['enabled'];
    final enabled = rawEnabled is bool ? rawEnabled : true;
    final rawStd = (json['standard_duration_seconds'] as num?)?.round() ??
        defaultStandardSeconds;
    final rawQueued = (json['queued_duration_seconds'] as num?)?.round() ??
        defaultQueuedSeconds;

    return NotificationSettings(
      enabled: enabled,
      standardDurationSeconds:
          rawStd.clamp(minStandardSeconds, maxStandardSeconds),
      queuedDurationSeconds:
          rawQueued.clamp(minQueuedSeconds, maxQueuedSeconds),
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is NotificationSettings &&
        other.enabled == enabled &&
        other.standardDurationSeconds == standardDurationSeconds &&
        other.queuedDurationSeconds == queuedDurationSeconds;
  }

  @override
  int get hashCode =>
      Object.hash(enabled, standardDurationSeconds, queuedDurationSeconds);
}

/// Persistencia de [NotificationSettings] sobre [SecureStorageAdapter].
class NotificationSettingsService {
  static const String keyNotificationSettings =
      'rc_pc_notification_settings_v1';

  final SecureStorageAdapter _storage;

  NotificationSettingsService({required SecureStorageAdapter storage})
      : _storage = storage;

  Future<NotificationSettings> loadSettings() async {
    try {
      final raw = await _storage.read(keyNotificationSettings);
      if (raw == null || raw.trim().isEmpty) {
        return NotificationSettings.defaultSettings;
      }
      final decoded = json.decode(raw);
      if (decoded is Map<String, dynamic>) {
        return NotificationSettings.fromJson(decoded);
      }
    } catch (_) {
      // Fallback seguro si el almacenamiento estaba corrupto
    }
    return NotificationSettings.defaultSettings;
  }

  Future<NotificationSettings> saveSettings(
      NotificationSettings settings) async {
    final normalized = settings.copyWith(
      enabled: settings.enabled,
      standardDurationSeconds: settings.standardDurationSeconds,
      queuedDurationSeconds: settings.queuedDurationSeconds,
    );
    try {
      await _storage.write(
        keyNotificationSettings,
        json.encode(normalized.toJson()),
      );
    } catch (_) {
      // Mantener el estado en memoria sin bloquear la UI
    }
    return normalized;
  }
}

/// Estado inmutable emitido por [PcNotificationController] para renderizar el overlay.
class PcNotificationOverlayState {
  final PcNotificationEvent? current;
  final int pendingCount;
  final Duration activeDuration;
  final bool isQueueMode;
  final NotificationSettings settings;

  const PcNotificationOverlayState({
    required this.current,
    required this.pendingCount,
    required this.activeDuration,
    required this.isQueueMode,
    required this.settings,
  });

  bool get isVisible => current != null;

  static const PcNotificationOverlayState initial = PcNotificationOverlayState(
    current: null,
    pendingCount: 0,
    activeDuration:
        Duration(seconds: NotificationSettings.defaultStandardSeconds),
    isQueueMode: false,
    settings: NotificationSettings.defaultSettings,
  );
}

typedef NotificationTimerFactory = Timer Function(
  Duration duration,
  void Function() callback,
);

/// Controlador FIFO estricto de notificaciones del PC.
///
/// Reglas de temporización:
/// - Si llega una sola notificación, permanece visible el tiempo estándar (`8 s` por defecto).
/// - Si hay cola (más de 1 notificación pendiente o llega otra mientras se muestra la actual),
///   el tiempo por notificación cambia automáticamente al tiempo en cola (`5 s` por defecto),
///   recalculando el tiempo restante de la notificación en curso.
/// - Permite descarte manual inmediato (avanza a la siguiente en cola o cierra el overlay).
class PcNotificationController {
  static const int maxQueueCapacity = 100;

  final NotificationSettingsService _settingsService;
  final DateTime Function() _clock;
  final NotificationTimerFactory _timerFactory;

  final Queue<PcNotificationEvent> _queue = Queue<PcNotificationEvent>();
  final StreamController<PcNotificationOverlayState> _stateController =
      StreamController<PcNotificationOverlayState>.broadcast();

  NotificationSettings _settings = NotificationSettings.defaultSettings;
  PcNotificationEvent? _current;
  DateTime? _currentShownAt;
  Duration _currentActiveDuration =
      NotificationSettings.defaultSettings.standardDuration;
  bool _inQueuedBurst = false;
  Timer? _dismissTimer;
  bool _isDisposed = false;

  PcNotificationController({
    required NotificationSettingsService settingsService,
    DateTime Function()? clock,
    NotificationTimerFactory? timerFactory,
  })  : _settingsService = settingsService,
        _clock = clock ?? DateTime.now,
        _timerFactory = timerFactory ?? Timer.new;

  Stream<PcNotificationOverlayState> get stateStream => _stateController.stream;
  NotificationSettings get settings => _settings;
  PcNotificationEvent? get currentNotification => _current;
  int get pendingCount => _queue.length;
  bool get isQueueMode => _inQueuedBurst || _queue.isNotEmpty;
  Duration get activeDuration => _currentActiveDuration;

  PcNotificationOverlayState get state => PcNotificationOverlayState(
        current: _current,
        pendingCount: _queue.length,
        activeDuration: _currentActiveDuration,
        isQueueMode: isQueueMode,
        settings: _settings,
      );

  /// Carga preferencias persistidas al iniciar la aplicación.
  Future<NotificationSettings> initialize() async {
    _settings = await _settingsService.loadSettings();
    _currentActiveDuration = _settings.standardDuration;
    _emitState();
    return _settings;
  }

  /// Actualiza y persiste los ajustes de notificaciones.
  /// Si el usuario desactiva las notificaciones, limpia de inmediato la cola y el overlay.
  Future<NotificationSettings> updateSettings(NotificationSettings next) async {
    _settings = await _settingsService.saveSettings(next);
    if (!_settings.enabled) {
      clearAll();
      return _settings;
    }

    if (_current != null) {
      final targetDuration =
          isQueueMode ? _settings.queuedDuration : _settings.standardDuration;
      _rescheduleCurrentTimerForDuration(targetDuration);
    } else {
      _currentActiveDuration = _settings.standardDuration;
      _emitState();
    }
    return _settings;
  }

  /// Encola una notificación entrante respetando orden FIFO estricto y deduplicación por `id`.
  void enqueue(PcNotificationEvent event) {
    if (_isDisposed || !_settings.enabled || !event.hasContent) {
      return;
    }

    if (_current != null && _current!.id == event.id) {
      return;
    }
    for (final queued in _queue) {
      if (queued.id == event.id) {
        return;
      }
    }

    if (_current == null) {
      _inQueuedBurst = false;
      _showNotification(event, useQueueDuration: false);
      return;
    }

    // Llega una nueva notificación mientras ya hay una visible -> activar modo cola
    if (_queue.length >= maxQueueCapacity) {
      _queue.removeFirst();
    }
    _queue.addLast(event);
    final enteredQueueMode = !_inQueuedBurst;
    _inQueuedBurst = true;

    if (enteredQueueMode) {
      _rescheduleCurrentTimerForDuration(_settings.queuedDuration);
    } else {
      _emitState();
    }
  }

  /// Descarta manualmente la notificación actual y pasa de inmediato a la siguiente en cola.
  void dismissCurrent() {
    if (_isDisposed || _current == null) {
      return;
    }
    _advanceToNext();
  }

  /// Limpia completamente la notificación activa y toda la cola pendiente.
  void clearAll() {
    if (_isDisposed) return;
    _cancelTimer();
    _queue.clear();
    _current = null;
    _currentShownAt = null;
    _inQueuedBurst = false;
    _currentActiveDuration = _settings.standardDuration;
    _emitState();
  }

  void _showNotification(
    PcNotificationEvent event, {
    required bool useQueueDuration,
  }) {
    _cancelTimer();
    _current = event;
    _currentShownAt = _clock();
    _currentActiveDuration = useQueueDuration
        ? _settings.queuedDuration
        : _settings.standardDuration;

    _dismissTimer = _timerFactory(_currentActiveDuration, _onAutoDismissTimer);
    _emitState();
  }

  void _rescheduleCurrentTimerForDuration(Duration targetDuration) {
    _cancelTimer();
    _currentActiveDuration = targetDuration;
    final shownAt = _currentShownAt;
    if (shownAt == null) {
      _dismissTimer = _timerFactory(targetDuration, _onAutoDismissTimer);
      _emitState();
      return;
    }

    final elapsed = _clock().difference(shownAt);
    final remaining = targetDuration - elapsed;
    if (remaining <= Duration.zero) {
      _advanceToNext();
      return;
    }

    _dismissTimer = _timerFactory(remaining, _onAutoDismissTimer);
    _emitState();
  }

  void _onAutoDismissTimer() {
    if (_isDisposed) return;
    _advanceToNext();
  }

  void _advanceToNext() {
    _cancelTimer();
    if (_queue.isNotEmpty) {
      final next = _queue.removeFirst();
      _inQueuedBurst = true;
      _showNotification(next, useQueueDuration: true);
      return;
    }

    _current = null;
    _currentShownAt = null;
    _inQueuedBurst = false;
    _currentActiveDuration = _settings.standardDuration;
    _emitState();
  }

  void _cancelTimer() {
    _dismissTimer?.cancel();
    _dismissTimer = null;
  }

  void _emitState() {
    if (!_isDisposed && !_stateController.isClosed) {
      _stateController.add(state);
    }
  }

  Future<void> dispose() async {
    _isDisposed = true;
    _cancelTimer();
    _queue.clear();
    _current = null;
    _currentShownAt = null;
    _inQueuedBurst = false;
    await _stateController.close();
  }
}
