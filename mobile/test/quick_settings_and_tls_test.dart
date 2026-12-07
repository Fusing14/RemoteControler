import 'package:test/test.dart';

import 'package:remote_controler_mobile/crypto/key_manager.dart';
import 'package:remote_controler_mobile/protocol/envelope_builder.dart';
import 'package:remote_controler_mobile/protocol/remote_models.dart';
import 'package:remote_controler_mobile/transport/certificate_pinning.dart';
import 'package:remote_controler_mobile/transport/control_client.dart';

void main() {
  group('SpotifyStatusSnapshot.fromJson - Parseo defensivo ante nulos/parciales',
      () {
    test('Soporta doubles, strings numéricos, is_liked null y listas corruptas',
        () {
      final snap = SpotifyStatusSnapshot.fromJson({
        'connected': true,
        'configured': true,
        'basic_mode': false,
        'is_playing': true,
        'has_active_track': true,
        'track_id': 'trk_edge_1',
        'title': 'Edge Song',
        'artist': 'Edge Artist',
        'progress_ms': 42000.7, // double en vez de int
        'duration_ms': '185000', // string numérico
        'volume_percent': 88.2, // double
        'is_liked': null, // token antiguo sin scope -> null silencioso
        'queue': [
          'elemento_invalido_ignorado',
          {
            'title': 'Next Track',
            'artist': 'Next Artist',
            'duration_ms': 123000.0,
          },
        ],
        'lyrics': {
          'available': true,
          'synced': true,
          'lines': [
            'ignorado',
            {'time_ms': 15000.5, 'text': 'Linea valida'},
          ],
          'plain': null,
        },
      });

      expect(snap.connected, isTrue);
      expect(snap.progressMs, equals(42001));
      expect(snap.durationMs, equals(185000));
      expect(snap.volumePercent, equals(88));
      expect(snap.isLiked, isNull);
      expect(snap.queue.length, equals(1));
      expect(snap.queue.first.title, equals('Next Track'));
      expect(snap.queue.first.durationMs, equals(123000));
      expect(snap.lyrics.available, isTrue);
      expect(snap.lyrics.lines.length, equals(1));
      expect(snap.lyrics.lines.first.timeMs, equals(15001));

      // copyWith optimista (ej. play/pause o like) nunca debe pisar la cola existente
      final optimistic = snap.copyWith(isPlaying: false, isLiked: true);
      expect(optimistic.queue.length, equals(1));
      expect(optimistic.queue.first.title, equals('Next Track'));
    });

    test('Parsea cola de Spotify con pistas sin carátula ni track_id', () {
      final snap = SpotifyStatusSnapshot.fromJson({
        'connected': true,
        'configured': true,
        'has_active_track': true,
        'title': 'Actual',
        'artist': 'Artista',
        'queue': [
          {
            'track_id': null,
            'title': 'Siguiente Automática',
            'artist': 'Playlist Artist',
            'album': null,
            'album_art_url': null,
            'duration_ms': 215000,
          },
          {
            'track_id': 'trk_2',
            'title': 'Pista 2',
            'artist': 'Artista 2',
            'album_art_url': 'https://i.scdn.co/image/ok.jpg',
            'duration_ms': 180000,
          },
        ],
      });
      expect(snap.queue.length, equals(2));
      expect(snap.queue[0].title, equals('Siguiente Automática'));
      expect(snap.queue[0].albumArtUrl, isNull);
      expect(snap.queue[1].albumArtUrl, equals('https://i.scdn.co/image/ok.jpg'));
    });
  });

  group('QuickSettingsSnapshot (Centro de Control Win + A)', () {
    test('Parsea estado completo y hardware no disponible limpiamente', () {
      final snap = QuickSettingsSnapshot.fromJson({
        'wifi': {'available': true, 'enabled': true, 'ssid': 'Fibra_5G'},
        'bluetooth': {'available': false, 'enabled': false},
        'brightness': {'available': true, 'level': 72.4, 'method': 'ddc_ci'},
        'night_light': {'available': true, 'enabled': true},
        'volume_percent': 65,
        'volume_muted': false,
        'output_device': 'Auriculares USB',
      });

      expect(snap.wifi.available, isTrue);
      expect(snap.wifi.enabled, isTrue);
      expect(snap.wifi.subtitle, equals('Fibra_5G'));
      expect(snap.bluetooth.available, isFalse);
      expect(snap.bluetooth.enabled, isFalse);
      expect(snap.brightness.available, isTrue);
      expect(snap.brightness.level, equals(72));
      expect(snap.brightness.method, equals('ddc_ci'));
      expect(snap.nightLight.available, isTrue);
      expect(snap.nightLight.enabled, isTrue);
      expect(snap.volumePercent, equals(65));
      expect(snap.outputDevice, equals('Auriculares USB'));

      final updated = snap.copyWith(
        brightness: snap.brightness.copyWith(level: 150),
        nightLight: snap.nightLight.copyWith(enabled: false),
      );
      expect(updated.brightness.level, equals(100));
      expect(updated.nightLight.enabled, isFalse);
      expect(QuickSettingsSnapshot.allowedSettings,
          containsAll(['bluetooth', 'wifi', 'brightness', 'night_light']));
    });

    test('Degrada a estados no disponibles si llegan campos vacíos o nulos',
        () {
      final empty = QuickSettingsSnapshot.fromJson({});
      expect(empty.wifi.available, isFalse);
      expect(empty.bluetooth.available, isFalse);
      expect(empty.brightness.available, isFalse);
      expect(empty.nightLight.available, isFalse);
      expect(empty.volumePercent, equals(50));
    });
  });

  group('TLS Real (wss://) y Certificate Pinning Estricto', () {
    test('hasValidFingerprint valida estrictamente 64 caracteres hex', () {
      expect(CertificatePinningVerifier.hasValidFingerprint('a' * 64), isTrue);
      expect(
        CertificatePinningVerifier.hasValidFingerprint(
            'AA:BB:CC:DD:' * 8), // 64 hex chars con separadores ':'
        isTrue,
      );
      expect(CertificatePinningVerifier.hasValidFingerprint(null), isFalse);
      expect(CertificatePinningVerifier.hasValidFingerprint(''), isFalse);
      expect(CertificatePinningVerifier.hasValidFingerprint('abc123'), isFalse);
      expect(CertificatePinningVerifier.hasValidFingerprint('z' * 64), isFalse);
    });

    test(
        'RemoteControlClient usa wss:// y bloquea conexión sin huella TLS (sin bypass silencioso)',
        () async {
      final storage = MemorySecureStorageAdapter();
      final km = KeyManager(storage: storage);
      await km.initialize();
      final builder = EnvelopeBuilder(keyManager: km);

      final clientNoPin = RemoteControlClient(
        hostEndpoint: '100.85.12.34:8443',
        envelopeBuilder: builder,
        pinnedCertFingerprint: null,
      );
      expect(
        clientNoPin.buildWebSocketUri().toString(),
        equals('wss://100.85.12.34:8443/ws/control'),
      );

      // Sin fingerprint anclado, connect() debe negarse de inmediato y marcar requiresRepair
      await clientNoPin.connect();
      expect(clientNoPin.state, equals(DeckConnectionState.disconnected));
      expect(clientNoPin.requiresRepair, isTrue);
      expect(clientNoPin.lastConnectionError, contains('QR'));
      await clientNoPin.dispose();
    });
  });
}
