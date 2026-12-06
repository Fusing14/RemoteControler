import 'dart:math' as math;
import 'package:test/test.dart';

import 'package:remote_controler_mobile/crypto/key_manager.dart';
import 'package:remote_controler_mobile/services/standby_service.dart';

void main() {
  group('StandbyService (Modo Reposo 30s, Wakelock y Supresión)', () {
    test('Timeout por defecto es exactamente 30s y activa modo reposo tras inactividad',
        () async {
      expect(
        StandbyService.defaultInactivityDuration,
        equals(const Duration(seconds: 30)),
      );

      final storage = MemorySecureStorageAdapter();
      final wakelock = NoOpWakelockAdapter();
      final svc = StandbyService(
        storage: storage,
        wakelockAdapter: wakelock,
        inactivityDuration: const Duration(milliseconds: 80),
      );

      await svc.initialize();
      expect(svc.isEnabled, isTrue);
      expect(wakelock.isEnabled, isTrue);
      expect(svc.isStandbyActive, isFalse);

      await Future<void>.delayed(const Duration(milliseconds: 130));
      expect(svc.isStandbyActive, isTrue);

      // Despertar al tocar sale inmediatamente de reposo
      svc.wakeUp();
      expect(svc.isStandbyActive, isFalse);

      await svc.dispose();
      expect(wakelock.isEnabled, isFalse);
    });

    test('Reinicia el temporizador de inactividad con cada interacción táctil',
        () async {
      final svc = StandbyService(
        storage: MemorySecureStorageAdapter(),
        wakelockAdapter: NoOpWakelockAdapter(),
        inactivityDuration: const Duration(milliseconds: 100),
      );

      await svc.initialize();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(svc.isStandbyActive, isFalse);

      // Actividad táctil a los 60ms -> reinicia la cuenta atrás
      svc.registerActivity();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(svc.isStandbyActive, isFalse);

      // Sin nueva actividad durante >100ms -> entra en reposo
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(svc.isStandbyActive, isTrue);

      await svc.dispose();
    });

    test('Suspende el modo reposo durante pantallas de streaming y lo reanuda al salir',
        () async {
      final svc = StandbyService(
        storage: MemorySecureStorageAdapter(),
        wakelockAdapter: NoOpWakelockAdapter(),
        inactivityDuration: const Duration(milliseconds: 70),
      );

      await svc.initialize();
      svc.acquireSuppression('screen_viewer');
      svc.acquireSuppression('camera_viewer');
      expect(svc.isSuppressed, isTrue);

      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(svc.isStandbyActive, isFalse);

      // Liberar solo una pantalla mantiene la supresión activa
      svc.releaseSuppression('screen_viewer');
      expect(svc.isSuppressed, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 110));
      expect(svc.isStandbyActive, isFalse);

      // Al salir de la última pantalla de streaming, reanuda el temporizador
      svc.releaseSuppression('camera_viewer');
      expect(svc.isSuppressed, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 110));
      expect(svc.isStandbyActive, isTrue);

      await svc.dispose();
    });

    test('Ciclo de vida desactiva wakelock en segundo plano y persiste preferencia ON/OFF',
        () async {
      final storage = MemorySecureStorageAdapter();
      final wakelock = NoOpWakelockAdapter();
      final svc = StandbyService(
        storage: storage,
        wakelockAdapter: wakelock,
        inactivityDuration: const Duration(milliseconds: 70),
      );

      await svc.initialize();
      expect(wakelock.isEnabled, isTrue);

      // Pasar a segundo plano -> wakelock OFF y no entra en standby
      await svc.onAppLifecycleChanged(isForeground: false);
      expect(wakelock.isEnabled, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 110));
      expect(svc.isStandbyActive, isFalse);

      // Volver a primer plano -> wakelock ON y reactiva temporizador
      await svc.onAppLifecycleChanged(isForeground: true);
      expect(wakelock.isEnabled, isTrue);

      // Desactivar desde Ajustes -> persiste y apaga wakelock
      await svc.setEnabled(false);
      expect(svc.isEnabled, isFalse);
      expect(wakelock.isEnabled, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 110));
      expect(svc.isStandbyActive, isFalse);

      await svc.dispose();

      // Nueva instancia lee la preferencia persistida (false)
      final wakelock2 = NoOpWakelockAdapter();
      final svc2 = StandbyService(
        storage: storage,
        wakelockAdapter: wakelock2,
      );
      await svc2.initialize();
      expect(svc2.isEnabled, isFalse);
      expect(wakelock2.isEnabled, isFalse);
      await svc2.dispose();
    });
  });

  group('AnalogClockGeometry (Ángulos de Agujas y OLED Pixel Shift)', () {
    test('Calcula ángulos exactos de hora, minuto y segundo', () {
      // 12:00:00 -> todas las agujas apuntando arriba (0 rad desde las 12)
      final noon = AnalogClockGeometry.fromDateTime(DateTime(2026, 12, 6, 12, 0, 0));
      expect(noon.hourAngleRad, closeTo(0.0, 1e-6));
      expect(noon.minuteAngleRad, closeTo(0.0, 1e-6));
      expect(noon.secondAngleRad, closeTo(0.0, 1e-6));
      expect(AnalogClockGeometry.toCanvasAngle(noon.hourAngleRad),
          closeTo(-math.pi / 2.0, 1e-6));

      // 03:00:00 -> hora a π/2 (90°), minuto y segundo a 0
      final three = AnalogClockGeometry.fromDateTime(DateTime(2026, 12, 6, 3, 0, 0));
      expect(three.hourAngleRad, closeTo(math.pi / 2.0, 1e-6));
      expect(three.minuteAngleRad, closeTo(0.0, 1e-6));
      expect(three.secondAngleRad, closeTo(0.0, 1e-6));

      // 06:30:00 -> minuto a π (180°), hora a 6.5/12 * 2π = 13π/12
      final sixThirty =
          AnalogClockGeometry.fromDateTime(DateTime(2026, 12, 6, 6, 30, 0));
      expect(sixThirty.minuteAngleRad, closeTo(math.pi, 1e-6));
      expect(sixThirty.hourAngleRad, closeTo((6.5 / 12.0) * 2.0 * math.pi, 1e-6));

      // 09:45:30 -> segundo a π (180°), minuto a 45.5/60 * 2π
      final nineFortyFive =
          AnalogClockGeometry.fromDateTime(DateTime(2026, 12, 6, 9, 45, 30));
      expect(nineFortyFive.secondAngleRad, closeTo(math.pi, 1e-6));
      expect(nineFortyFive.minuteAngleRad,
          closeTo((45.5 / 60.0) * 2.0 * math.pi, 1e-6));
      expect(nineFortyFive.hourAngleRad,
          closeTo(((9 + 45.5 / 60.0) / 12.0) * 2.0 * math.pi, 1e-6));
    });

    test('OLED Pixel Shift permanece acotado en ±6 px y varía cada minuto + fecha limpia',
        () {
      final t1 = DateTime(2026, 12, 6, 16, 35, 10);
      final t2 = DateTime(2026, 12, 6, 16, 36, 10);

      final s1 = AnalogClockGeometry.computeOledPixelShift(t1, maxOffsetPx: 6.0);
      final s2 = AnalogClockGeometry.computeOledPixelShift(t2, maxOffsetPx: 6.0);

      expect(s1.dx.abs(), lessThanOrEqualTo(6.0));
      expect(s1.dy.abs(), lessThanOrEqualTo(6.0));
      expect(s2.dx.abs(), lessThanOrEqualTo(6.0));
      expect(s2.dy.abs(), lessThanOrEqualTo(6.0));
      expect(s1.dx == s2.dx && s1.dy == s2.dy, isFalse);

      // 6 de diciembre de 2026 es domingo
      expect(AnalogClockGeometry.formatSubtleDate(t1), equals('DOM, 6 DIC'));
    });
  });
}
