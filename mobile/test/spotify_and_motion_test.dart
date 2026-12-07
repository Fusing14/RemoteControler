import 'package:test/test.dart';

import 'package:remote_controler_mobile/protocol/remote_models.dart';
import 'package:remote_controler_mobile/ui/utils/motion_spec.dart';

void main() {
  group('SpotifyStatusSnapshot, Cola y Letras (LRCLIB)', () {
    test('Parsea estado completo con carátula, cola y letras sincronizadas', () {
      final snap = SpotifyStatusSnapshot.fromMap({
        'connected': true,
        'configured': true,
        'basic_mode': false,
        'spotify_running': true,
        'is_playing': true,
        'has_active_track': true,
        'track_id': 'trk_01',
        'title': 'Starboy',
        'artist': 'The Weeknd, Daft Punk',
        'album': 'Starboy',
        'album_art_url': 'https://i.scdn.co/image/starboy.jpg',
        'progress_ms': 48000,
        'duration_ms': 230453,
        'shuffle_state': true,
        'repeat_state': 'context',
        'volume_percent': 72,
        'device_name': 'PC Gaming',
        'is_liked': true,
        'queue': [
          {
            'track_id': 'trk_02',
            'title': 'Instant Crush',
            'artist': 'Daft Punk',
            'album': 'Random Access Memories',
            'album_art_url': 'https://i.scdn.co/image/ram.jpg',
            'duration_ms': 337000,
          },
          {
            'track_id': 'trk_03',
            'title': 'Get Lucky',
            'artist': 'Daft Punk, Pharrell Williams',
            'album_art_url': 'http://insecure.example.com/blocked.jpg',
            'duration_ms': 248000,
          },
        ],
        'lyrics': {
          'available': true,
          'synced': true,
          'lines': [
            {'time_ms': 10000, 'text': 'Primera estrofa'},
            {'time_ms': 45000, 'text': 'Estribillo activo'},
            {'time_ms': 75000, 'text': 'Segunda estrofa'},
          ],
          'plain': 'Primera estrofa\nEstribillo activo\nSegunda estrofa',
        },
      });

      expect(snap.connected, isTrue);
      expect(snap.basicMode, isFalse);
      expect(snap.isPlaying, isTrue);
      expect(snap.hasActiveTrack, isTrue);
      expect(snap.title, equals('Starboy'));
      expect(snap.artist, equals('The Weeknd, Daft Punk'));
      expect(snap.albumArtUrl, equals('https://i.scdn.co/image/starboy.jpg'));
      expect(snap.shuffleState, isTrue);
      expect(snap.repeatState, equals('context'));
      expect(snap.volumePercent, equals(72));
      expect(snap.deviceName, equals('PC Gaming'));
      expect(snap.isLiked, isTrue);

      expect(snap.queue.length, equals(2));
      expect(snap.queue[0].title, equals('Instant Crush'));
      expect(snap.queue[0].albumArtUrl, equals('https://i.scdn.co/image/ram.jpg'));
      // URLs no HTTPS se descartan por política Zero-Trust
      expect(snap.queue[1].albumArtUrl, isNull);

      expect(snap.lyrics.available, isTrue);
      expect(snap.lyrics.synced, isTrue);
      expect(snap.lyrics.activeLineIndex(5000), equals(-1));
      // Con compensación de latencia por defecto (250ms), 44800ms ya selecciona la línea de 45000ms
      expect(snap.lyrics.activeLineIndex(44800), equals(1));
      expect(snap.lyrics.activeLineIndex(44800, leadMs: 0), equals(0));
      expect(snap.lyrics.activeLineIndex(48000), equals(1));
      expect(snap.lyrics.activeLineIndex(90000), equals(2));
    });

    test('Maneja letras no disponibles, letras planas y modo básico limpio', () {
      final noLyrics = SpotifyLyrics.fromMap({'available': false});
      expect(noLyrics.available, isFalse);
      expect(noLyrics.synced, isFalse);
      expect(noLyrics.lines, isEmpty);
      expect(noLyrics.activeLineIndex(10000), equals(-1));

      final plainLyrics = SpotifyLyrics.fromMap({
        'available': true,
        'synced': false,
        'lines': const [],
        'plain': 'Línea 1\nLínea 2',
      });
      expect(plainLyrics.available, isTrue);
      expect(plainLyrics.synced, isFalse);
      expect(plainLyrics.plain, equals('Línea 1\nLínea 2'));
      expect(plainLyrics.activeLineIndex(10000), equals(-1));

      final basicSnap = SpotifyStatusSnapshot.fromMap({
        'connected': false,
        'configured': false,
        'basic_mode': true,
        'spotify_running': true,
        'setup_hint': 'Modo básico activo.',
      });
      expect(basicSnap.connected, isFalse);
      expect(basicSnap.basicMode, isTrue);
      expect(basicSnap.hasActiveTrack, isFalse);
      expect(basicSnap.queue, isEmpty);
      expect(basicSnap.lyrics.available, isFalse);
    });

    test('Formateo de tiempo, ciclo de repetición y copyWith optimista', () {
      expect(SpotifyStatusSnapshot.formatDurationMs(0), equals('0:00'));
      expect(SpotifyStatusSnapshot.formatDurationMs(65000), equals('1:05'));
      expect(SpotifyStatusSnapshot.formatDurationMs(230000), equals('3:50'));
      expect(SpotifyStatusSnapshot.formatDurationMs(-500), equals('0:00'));

      expect(SpotifyStatusSnapshot.nextRepeatState('off'), equals('context'));
      expect(SpotifyStatusSnapshot.nextRepeatState('context'), equals('track'));
      expect(SpotifyStatusSnapshot.nextRepeatState('track'), equals('off'));

      final base = SpotifyStatusSnapshot.fromMap({
        'connected': true,
        'is_playing': false,
        'shuffle_state': false,
        'repeat_state': 'off',
        'volume_percent': 40,
      });
      final updated = base.copyWith(
        isPlaying: true,
        shuffleState: true,
        repeatState: 'track',
        volumePercent: 120, // Debe acotarse a 100
        isLiked: true,
      );
      expect(updated.isPlaying, isTrue);
      expect(updated.shuffleState, isTrue);
      expect(updated.repeatState, equals('track'));
      expect(updated.volumePercent, equals(100));
      expect(updated.isLiked, isTrue);
      expect(SpotifyStatusSnapshot.allowedActions.contains('toggle_like'), isTrue);
    });
  });

  group('AppMotionSpec (Animaciones Suaves Anti-Mareo y Accesibilidad)', () {
    test('Mantiene duraciones cortas y rangos anti-mareo estándar', () {
      expect(AppMotionSpec.microDuration, equals(const Duration(milliseconds: 160)));
      expect(
        AppMotionSpec.stateDuration.inMilliseconds,
        inInclusiveRange(220, 260),
      );
      expect(AppMotionSpec.routeDuration, equals(const Duration(milliseconds: 280)));
      expect(AppMotionSpec.subtleSlideFraction, closeTo(0.03, 1e-6));
      expect(AppMotionSpec.pressedScale, inInclusiveRange(0.96, 0.98));

      expect(
        AppMotionSpec.resolveDuration(
          AppMotionSpec.routeDuration,
          disableAnimations: false,
        ),
        equals(const Duration(milliseconds: 280)),
      );
      expect(
        AppMotionSpec.resolvePressedScale(
          pressed: true,
          disableAnimations: false,
        ),
        closeTo(0.97, 1e-6),
      );
      expect(
        AppMotionSpec.resolvePressedScale(
          pressed: false,
          disableAnimations: false,
        ),
        equals(1.0),
      );
      expect(
        AppMotionSpec.resolveSlideFraction(disableAnimations: false),
        closeTo(0.03, 1e-6),
      );
    });

    test('Respeta estrictamente disableAnimations (reducción de movimiento)', () {
      expect(
        AppMotionSpec.resolveDuration(
          AppMotionSpec.microDuration,
          disableAnimations: true,
        ),
        equals(Duration.zero),
      );
      expect(
        AppMotionSpec.resolveDuration(
          AppMotionSpec.stateDuration,
          disableAnimations: true,
        ),
        equals(Duration.zero),
      );
      expect(
        AppMotionSpec.resolveDuration(
          AppMotionSpec.routeDuration,
          disableAnimations: true,
        ),
        equals(Duration.zero),
      );
      expect(
        AppMotionSpec.resolvePressedScale(
          pressed: true,
          disableAnimations: true,
        ),
        equals(1.0),
      );
      expect(
        AppMotionSpec.resolveSlideFraction(disableAnimations: true),
        equals(0.0),
      );
    });
  });
}
