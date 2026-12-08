import 'dart:async';
import 'dart:convert';
import 'package:test/test.dart';

import 'package:remote_controler_mobile/crypto/key_manager.dart';
import 'package:remote_controler_mobile/protocol/envelope_builder.dart';
import 'package:remote_controler_mobile/protocol/remote_models.dart';
import 'package:remote_controler_mobile/services/notification_settings_service.dart';
import 'package:remote_controler_mobile/transport/control_client.dart';

/// Temporizador determinista controlable para pruebas rápidas y exactas de tiempos (8s vs 5s).
class _FakeTimer implements Timer {
  final Duration duration;
  final void Function() callback;
  bool _active = true;
  int _tick = 0;

  _FakeTimer(this.duration, this.callback);

  @override
  bool get isActive => _active;

  @override
  int get tick => _tick;

  @override
  void cancel() {
    _active = false;
  }

  void fire() {
    if (!_active) return;
    _active = false;
    _tick++;
    callback();
  }
}

PcNotificationEvent _makeEvent(
  String id, {
  String appName = 'Discord',
  String title = 'Nuevo mensaje',
  String body = 'Hola desde Windows',
  int timestamp = 1735689600,
}) {
  return PcNotificationEvent(
    id: id,
    appName: appName,
    title: title,
    body: body,
    timestamp: timestamp,
  );
}

void main() {
  group('PcNotificationEvent & RemoteControlClient push stream', () {
    test('parsea, sanitiza caracteres de control y trunca longitudes máximas',
        () {
      final event = PcNotificationEvent.fromMap({
        'type': 'PC_NOTIFICATION',
        'id': 402,
        'app_name': 'App\x00\x07Name${'A' * 120}',
        'title': 'Título\x01\nConSalto${'T' * 200}',
        'body': 'Línea 1\x00\r\nLínea 2\n\n\n\nLínea 3 ${'B' * 600}',
        'timestamp': 1735689600,
      });

      expect(event.id, equals('402'));
      expect(event.appName.length,
          lessThanOrEqualTo(PcNotificationEvent.maxAppNameLength));
      expect(event.title.length,
          lessThanOrEqualTo(PcNotificationEvent.maxTitleLength));
      expect(event.body.length,
          lessThanOrEqualTo(PcNotificationEvent.maxBodyLength));
      expect(event.appName.contains('\x00'), isFalse);
      expect(event.title.contains('\n'), isFalse);
      expect(event.body.contains('\n\n\n'), isFalse);
      expect(event.hasContent, isTrue);
    });

    test('RemoteControlClient emite PC_NOTIFICATION en notificationStream',
        () async {
      final storage = MemorySecureStorageAdapter();
      final km = KeyManager(storage: storage);
      await km.ensureInitialized();
      final client = RemoteControlClient(
        hostEndpoint: '100.64.0.10:8443',
        envelopeBuilder: EnvelopeBuilder(keyManager: km),
      );

      final received = <PcNotificationEvent>[];
      final sub = client.notificationStream.listen(received.add);

      client.processIncomingMessage(json.encode({
        'type': 'PC_NOTIFICATION',
        'id': 77,
        'app_name': 'WhatsApp',
        'title': 'Elena',
        'body': 'Llegué a casa',
        'timestamp': 1735689610,
      }));
      // Un PONG no debe contaminar el stream de notificaciones
      client.processIncomingMessage(json.encode({'type': 'PONG'}));

      await Future<void>.delayed(Duration.zero);
      expect(received, hasLength(1));
      expect(received.first.id, equals('77'));
      expect(received.first.appName, equals('WhatsApp'));
      expect(received.first.title, equals('Elena'));
      expect(received.first.body, equals('Llegué a casa'));

      await sub.cancel();
      await client.dispose();
    });
  });

  group('NotificationSettingsService', () {
    test('valores por defecto (activado, 8s estándar, 5s cola) y persistencia',
        () async {
      final storage = MemorySecureStorageAdapter();
      final service = NotificationSettingsService(storage: storage);

      final defaults = await service.loadSettings();
      expect(defaults.enabled, isTrue);
      expect(defaults.standardDurationSeconds, equals(8));
      expect(defaults.queuedDurationSeconds, equals(5));

      final saved = await service.saveSettings(
        const NotificationSettings(
          enabled: false,
          standardDurationSeconds: 99, // Debe acotarse a 15
          queuedDurationSeconds: 1, // Debe acotarse a 3
        ),
      );
      expect(saved.enabled, isFalse);
      expect(saved.standardDurationSeconds, equals(15));
      expect(saved.queuedDurationSeconds, equals(3));

      final reloaded = await service.loadSettings();
      expect(reloaded, equals(saved));
    });
  });

  group('PcNotificationController (cola FIFO, 8s -> 5s, descarte y toggle)',
      () {
    test(
        'una sola notificación dura el tiempo estándar (8s) y luego desaparece',
        () async {
      final storage = MemorySecureStorageAdapter();
      final service = NotificationSettingsService(storage: storage);
      var now = DateTime.utc(2026, 12, 8, 12, 0, 0);
      final timers = <_FakeTimer>[];

      final controller = PcNotificationController(
        settingsService: service,
        clock: () => now,
        timerFactory: (duration, cb) {
          final t = _FakeTimer(duration, cb);
          timers.add(t);
          return t;
        },
      );
      await controller.initialize();

      controller.enqueue(_makeEvent('1', title: 'Única'));
      expect(controller.currentNotification?.id, equals('1'));
      expect(controller.pendingCount, equals(0));
      expect(controller.isQueueMode, isFalse);
      expect(controller.activeDuration, equals(const Duration(seconds: 8)));
      expect(timers.last.duration, equals(const Duration(seconds: 8)));

      timers.last.fire();
      expect(controller.currentNotification, isNull);
      expect(controller.state.isVisible, isFalse);

      await controller.dispose();
    });

    test(
        'cola FIFO estricta y cambio automático de 8s a 5s cuando llega otra notificación',
        () async {
      final storage = MemorySecureStorageAdapter();
      final service = NotificationSettingsService(storage: storage);
      var now = DateTime.utc(2026, 12, 8, 12, 0, 0);
      final timers = <_FakeTimer>[];

      final controller = PcNotificationController(
        settingsService: service,
        clock: () => now,
        timerFactory: (duration, cb) {
          final t = _FakeTimer(duration, cb);
          timers.add(t);
          return t;
        },
      );
      await controller.initialize();

      // 1. Llega A sola -> temporizador estándar 8s
      controller.enqueue(_makeEvent('A', title: 'Primera'));
      expect(controller.currentNotification?.id, equals('A'));
      expect(timers.last.duration, equals(const Duration(seconds: 8)));

      // 2. Pasan 2s y llegan B y C -> A cambia automáticamente a duración en cola (5s - 2s = 3s restantes)
      now = now.add(const Duration(seconds: 2));
      controller.enqueue(_makeEvent('B', title: 'Segunda'));
      controller.enqueue(_makeEvent('C', title: 'Tercera'));
      // Duplicado de B debe ignorarse
      controller.enqueue(_makeEvent('B', title: 'Duplicada'));

      expect(controller.currentNotification?.id, equals('A'));
      expect(controller.pendingCount, equals(2));
      expect(controller.isQueueMode, isTrue);
      expect(controller.activeDuration, equals(const Duration(seconds: 5)));
      expect(timers.last.duration, equals(const Duration(seconds: 3)));

      // 3. Expira A -> pasa a B con 5s
      now = now.add(const Duration(seconds: 3));
      timers.last.fire();
      expect(controller.currentNotification?.id, equals('B'));
      expect(controller.pendingCount, equals(1));
      expect(timers.last.duration, equals(const Duration(seconds: 5)));

      // 4. Expira B -> pasa a C con 5s (parte de la misma ráfaga en cola)
      now = now.add(const Duration(seconds: 5));
      timers.last.fire();
      expect(controller.currentNotification?.id, equals('C'));
      expect(controller.pendingCount, equals(0));
      expect(timers.last.duration, equals(const Duration(seconds: 5)));

      // 5. Expira C -> overlay vacío; la siguiente notificación aislada vuelve a 8s
      now = now.add(const Duration(seconds: 5));
      timers.last.fire();
      expect(controller.currentNotification, isNull);
      expect(controller.isQueueMode, isFalse);

      controller.enqueue(_makeEvent('D', title: 'Aislada tras vaciar'));
      expect(controller.currentNotification?.id, equals('D'));
      expect(controller.activeDuration, equals(const Duration(seconds: 8)));
      expect(timers.last.duration, equals(const Duration(seconds: 8)));

      await controller.dispose();
    });

    test(
        'si la notificación actual ya superó los 5s al llegar otra, avanza inmediatamente a la cola',
        () async {
      final storage = MemorySecureStorageAdapter();
      final service = NotificationSettingsService(storage: storage);
      var now = DateTime.utc(2026, 12, 8, 12, 0, 0);
      final timers = <_FakeTimer>[];

      final controller = PcNotificationController(
        settingsService: service,
        clock: () => now,
        timerFactory: (duration, cb) {
          final t = _FakeTimer(duration, cb);
          timers.add(t);
          return t;
        },
      );
      await controller.initialize();

      controller.enqueue(_makeEvent('A'));
      now = now.add(const Duration(seconds: 6));
      controller.enqueue(_makeEvent('B'));

      // Como A ya llevó 6s (>= 5s), B toma el relevo de inmediato con 5s
      expect(controller.currentNotification?.id, equals('B'));
      expect(controller.pendingCount, equals(0));
      expect(timers.last.duration, equals(const Duration(seconds: 5)));

      await controller.dispose();
    });

    test('descarte manual inmediato avanza a la siguiente o cierra el overlay',
        () async {
      final storage = MemorySecureStorageAdapter();
      final service = NotificationSettingsService(storage: storage);
      final timers = <_FakeTimer>[];

      final controller = PcNotificationController(
        settingsService: service,
        timerFactory: (duration, cb) {
          final t = _FakeTimer(duration, cb);
          timers.add(t);
          return t;
        },
      );
      await controller.initialize();

      controller.enqueue(_makeEvent('1'));
      controller.enqueue(_makeEvent('2'));
      expect(controller.currentNotification?.id, equals('1'));

      controller.dismissCurrent();
      expect(controller.currentNotification?.id, equals('2'));
      expect(controller.pendingCount, equals(0));

      controller.dismissCurrent();
      expect(controller.currentNotification, isNull);
      expect(controller.state.isVisible, isFalse);

      await controller.dispose();
    });

    test(
        'desactivar preferencia ignora nuevas notificaciones y limpia las activas',
        () async {
      final storage = MemorySecureStorageAdapter();
      final service = NotificationSettingsService(storage: storage);

      final controller = PcNotificationController(
        settingsService: service,
        timerFactory: (d, cb) => _FakeTimer(d, cb),
      );
      await controller.initialize();

      controller.enqueue(_makeEvent('1'));
      controller.enqueue(_makeEvent('2'));
      expect(controller.state.isVisible, isTrue);

      await controller.updateSettings(
        controller.settings.copyWith(enabled: false),
      );
      expect(controller.state.isVisible, isFalse);
      expect(controller.pendingCount, equals(0));

      // Nuevas notificaciones son ignoradas mientras esté desactivado
      controller.enqueue(_makeEvent('3'));
      expect(controller.state.isVisible, isFalse);
      expect(controller.currentNotification, isNull);

      // Al reactivar vuelve a aceptar notificaciones con tiempos personalizados
      await controller.updateSettings(
        const NotificationSettings(
          enabled: true,
          standardDurationSeconds: 11,
          queuedDurationSeconds: 4,
        ),
      );
      controller.enqueue(_makeEvent('4'));
      expect(controller.currentNotification?.id, equals('4'));
      expect(controller.activeDuration, equals(const Duration(seconds: 11)));

      await controller.dispose();
    });
  });
}
