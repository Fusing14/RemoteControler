/// Servicio puro en Dart para el Modo Reposo (Standby tras 30s de inactividad),
/// control de Wakelock en ciclo de vida, supresión en pantallas de streaming en vivo
/// y cálculos geométricos de precisión para el reloj analógico minimalista + OLED Pixel Shift.
library;

import 'dart:async';
import 'dart:math' as math;

import '../crypto/key_manager.dart';

/// Contrato de plataforma para activar/desactivar el Wakelock de pantalla sin acoplar
/// la lógica de negocio a canales nativos de Flutter (testeable en Dart puro).
abstract class WakelockAdapter {
  Future<void> enable();
  Future<void> disable();
}

/// Implementación no-op por defecto para pruebas unitarias en Dart puro.
class NoOpWakelockAdapter implements WakelockAdapter {
  bool isEnabled = false;
  int enableCalls = 0;
  int disableCalls = 0;

  @override
  Future<void> enable() async {
    isEnabled = true;
    enableCalls++;
  }

  @override
  Future<void> disable() async {
    isEnabled = false;
    disableCalls++;
  }
}

/// Estado inmutable del Modo Reposo emitido por [StandbyService].
class StandbyState {
  final bool enabled;
  final bool isStandbyActive;
  final bool isSuppressed;
  final bool isAppForeground;

  const StandbyState({
    required this.enabled,
    required this.isStandbyActive,
    required this.isSuppressed,
    required this.isAppForeground,
  });

  static const StandbyState initial = StandbyState(
    enabled: true,
    isStandbyActive: false,
    isSuppressed: false,
    isAppForeground: true,
  );
}

/// Cálculos matemáticos de precisión para el reloj analógico y protección OLED Pixel Shift.
class AnalogClockGeometry {
  /// Ángulo en radianes desde las 12 en punto en sentido horario [0, 2π).
  final double hourAngleRad;
  final double minuteAngleRad;
  final double secondAngleRad;

  const AnalogClockGeometry({
    required this.hourAngleRad,
    required this.minuteAngleRad,
    required this.secondAngleRad,
  });

  /// Calcula los ángulos exactos de hora, minuto y segundo para un instante [now].
  /// Incluye progresión continua de hora y minuto para movimiento suave y preciso.
  factory AnalogClockGeometry.fromDateTime(DateTime now) {
    const twoPi = 2.0 * math.pi;
    final seconds = now.second.toDouble();
    final minutes = now.minute + (seconds / 60.0);
    final hours = (now.hour % 12) + (minutes / 60.0);

    return AnalogClockGeometry(
      hourAngleRad: (hours / 12.0) * twoPi,
      minuteAngleRad: (minutes / 60.0) * twoPi,
      secondAngleRad: (seconds / 60.0) * twoPi,
    );
  }

  /// Convierte un ángulo horario desde las 12 en punto al ángulo estándar de Canvas
  /// (donde 0 rad apunta a las 3 y -π/2 apunta a las 12).
  static double toCanvasAngle(double clockwiseFromTopRad) =>
      clockwiseFromTopRad - (math.pi / 2.0);

  /// Desplazamiento suave determinista (±[maxOffsetPx] en X/Y) actualizado cada minuto
  /// para prevenir quemado (burn-in) en pantallas OLED / AMOLED.
  static ({double dx, double dy}) computeOledPixelShift(
    DateTime now, {
    double maxOffsetPx = 6.0,
  }) {
    final minuteBucket = (now.hour * 60) + now.minute;
    final dx = math.cos(minuteBucket * 0.73) * maxOffsetPx;
    final dy = math.sin(minuteBucket * 0.53) * maxOffsetPx;
    return (
      dx: dx.clamp(-maxOffsetPx, maxOffsetPx),
      dy: dy.clamp(-maxOffsetPx, maxOffsetPx),
    );
  }

  static const List<String> _weekdaysEs = [
    'LUN',
    'MAR',
    'MIÉ',
    'JUE',
    'VIE',
    'SÁB',
    'DOM',
  ];

  static const List<String> _monthsEs = [
    'ENE',
    'FEB',
    'MAR',
    'ABR',
    'MAY',
    'JUN',
    'JUL',
    'AGO',
    'SEP',
    'OCT',
    'NOV',
    'DIC',
  ];

  /// Formatea la fecha de forma discreta y compacta (ej. "DOM, 6 DIC").
  static String formatSubtleDate(DateTime now) {
    final dayName = _weekdaysEs[(now.weekday - 1).clamp(0, 6)];
    final monthName = _monthsEs[(now.month - 1).clamp(0, 11)];
    return '$dayName, ${now.day} $monthName';
  }
}

/// Controlador central del Modo Reposo (30 segundos de inactividad por defecto).
/// Gestiona el temporizador, persistencia de preferencia, supresión en pantallas de
/// streaming en vivo y activación/desactivación segura del Wakelock según el ciclo de vida.
class StandbyService {
  static const String keyStandbyEnabled = 'rc_standby_enabled_v1';
  static const Duration defaultInactivityDuration = Duration(seconds: 30);

  final SecureStorageAdapter _storage;
  final WakelockAdapter _wakelock;
  final Duration inactivityDuration;

  final StreamController<StandbyState> _stateController =
      StreamController<StandbyState>.broadcast();
  final Set<String> _suppressionTokens = {};

  Timer? _inactivityTimer;
  bool _enabled = true;
  bool _isStandbyActive = false;
  bool _isAppForeground = true;
  bool _isDisposed = false;

  StandbyService({
    required SecureStorageAdapter storage,
    WakelockAdapter? wakelockAdapter,
    this.inactivityDuration = defaultInactivityDuration,
  })  : _storage = storage,
        _wakelock = wakelockAdapter ?? NoOpWakelockAdapter();

  Stream<StandbyState> get stateStream => _stateController.stream;
  bool get isEnabled => _enabled;
  bool get isStandbyActive => _isStandbyActive;
  bool get isSuppressed => _suppressionTokens.isNotEmpty;
  bool get isAppForeground => _isAppForeground;

  StandbyState get state => StandbyState(
        enabled: _enabled,
        isStandbyActive: _isStandbyActive,
        isSuppressed: isSuppressed,
        isAppForeground: _isAppForeground,
      );

  /// Carga la preferencia persistida (activado por defecto) y arranca el ciclo si procede.
  Future<void> initialize() async {
    try {
      final raw = await _storage.read(keyStandbyEnabled);
      if (raw != null) {
        final cleaned = raw.trim().toLowerCase();
        _enabled = cleaned != 'false' && cleaned != '0';
      } else {
        _enabled = true;
      }
    } catch (_) {
      _enabled = true;
    }

    await _syncWakelock();
    _restartTimerIfEligible();
    _emitState();
  }

  /// Activa o desactiva el Modo Reposo y persiste la preferencia del usuario.
  Future<void> setEnabled(bool enabled) async {
    _enabled = enabled;
    try {
      await _storage.write(keyStandbyEnabled, enabled ? 'true' : 'false');
    } catch (_) {}

    if (!_enabled) {
      _cancelTimer();
      _isStandbyActive = false;
    } else {
      _restartTimerIfEligible();
    }
    await _syncWakelock();
    _emitState();
  }

  /// Registra cualquier actividad táctil del usuario y reinicia el temporizador de 30s.
  void registerActivity() {
    if (_isDisposed) return;
    final wasStandby = _isStandbyActive;
    if (wasStandby) {
      _isStandbyActive = false;
    }
    _restartTimerIfEligible();
    if (wasStandby) {
      _emitState();
    }
  }

  /// Despierta inmediatamente la aplicación desde el Modo Reposo y reinicia el temporizador.
  void wakeUp() {
    if (_isDisposed) return;
    final wasStandby = _isStandbyActive;
    _isStandbyActive = false;
    _restartTimerIfEligible();
    if (wasStandby) {
      _emitState();
    }
  }

  /// Pausa temporalmente el Modo Reposo (ej. durante ScreenViewerScreen o CameraViewerScreen).
  void acquireSuppression(String token) {
    if (_isDisposed) return;
    final clean = token.trim();
    if (clean.isEmpty) return;
    final added = _suppressionTokens.add(clean);
    if (added) {
      _cancelTimer();
      _isStandbyActive = false;
      _emitState();
    }
  }

  /// Libera una supresión previa y reanuda el temporizador si no quedan supresiones activas.
  void releaseSuppression(String token) {
    if (_isDisposed) return;
    final removed = _suppressionTokens.remove(token.trim());
    if (removed) {
      _restartTimerIfEligible();
      _emitState();
    }
  }

  /// Gestiona de forma estricta el ciclo de vida de la app:
  /// - Primer plano (resumed): activa wakelock y reinicia temporizador de 30s.
  /// - Segundo plano (paused/inactive/hidden/detached): desactiva wakelock inmediatamente
  ///   y cancela el temporizador para permitir el bloqueo normal del teléfono.
  Future<void> onAppLifecycleChanged({required bool isForeground}) async {
    if (_isDisposed) return;
    _isAppForeground = isForeground;

    if (!isForeground) {
      _cancelTimer();
      _isStandbyActive = false;
      await _wakelock.disable();
    } else {
      await _syncWakelock();
      _restartTimerIfEligible();
    }
    _emitState();
  }

  Future<void> _syncWakelock() async {
    if (_isDisposed) return;
    if (_isAppForeground && _enabled) {
      await _wakelock.enable();
    } else {
      await _wakelock.disable();
    }
  }

  void _restartTimerIfEligible() {
    _cancelTimer();
    if (_isDisposed || !_enabled || !_isAppForeground || isSuppressed) {
      return;
    }
    _inactivityTimer = Timer(inactivityDuration, _onInactivityTimeout);
  }

  void _onInactivityTimeout() {
    if (_isDisposed || !_enabled || !_isAppForeground || isSuppressed) {
      return;
    }
    _isStandbyActive = true;
    _emitState();
  }

  void _cancelTimer() {
    _inactivityTimer?.cancel();
    _inactivityTimer = null;
  }

  void _emitState() {
    if (!_isDisposed && !_stateController.isClosed) {
      _stateController.add(state);
    }
  }

  Future<void> dispose() async {
    _isDisposed = true;
    _cancelTimer();
    _suppressionTokens.clear();
    _isStandbyActive = false;
    await _wakelock.disable();
    await _stateController.close();
  }
}
