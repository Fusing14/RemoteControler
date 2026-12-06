import 'package:test/test.dart';

import 'package:remote_controler_mobile/protocol/remote_models.dart';

void main() {
  group('AudioMixerState y AudioSessionInfo', () {
    test('Parsea sesiones de audio y aplica clamping seguro [0.0..1.0]', () {
      final state = AudioMixerState.fromMap({
        'available': true,
        'master_volume': 0.72,
        'master_muted': false,
        'sessions': [
          {
            'pid': 1024,
            'name': 'Spotify.exe',
            'display_name': 'Spotify',
            'volume': 0.55,
            'muted': false,
          },
          {
            'pid': 2048,
            'name': 'chrome.exe',
            'display_name': 'Google Chrome',
            'volume': 1.4, // Fuera de rango -> debe acotarse a 1.0
            'muted': true,
          },
        ],
      });

      expect(state.available, isTrue);
      expect(state.masterVolume, closeTo(0.72, 0.001));
      expect(state.masterMuted, isFalse);
      expect(state.sessions.length, equals(2));
      expect(state.sessions[0].displayName, equals('Spotify'));
      expect(state.sessions[1].volume, equals(1.0));
      expect(state.sessions[1].muted, isTrue);

      final updated = state.sessions[0].copyWith(volume: -0.5, muted: true);
      expect(updated.volume, equals(0.0));
      expect(updated.muted, isTrue);
    });
  });

  group('InputPadHelper (Trackpad y Teclado Remoto)', () {
    test('Acota deltas de movimiento/scroll y valida allowlist de teclas', () {
      expect(
          InputPadHelper.buildMovePayload(900, -800), equals({'dx': 500, 'dy': -500}));
      expect(InputPadHelper.buildScrollPayload(deltaY: -5000, deltaX: 5000),
          equals({'delta_y': -2400, 'delta_x': 2400}));

      expect(InputPadHelper.buildKeyboardKeyPayload('ENTER'),
          equals({'key': 'enter'}));
      expect(InputPadHelper.isAllowedSpecialKey('alt_tab'), isTrue);
      expect(InputPadHelper.isAllowedSpecialKey('win_r'), isFalse);
      expect(() => InputPadHelper.buildKeyboardKeyPayload('win_r'),
          throwsArgumentError);
    });
  });

  group('SystemStatsSnapshot (Monitor de Rendimiento)', () {
    test('Parsea métricas completas y tolera sensores GPU nulos limpiamente',
        () {
      final snap = SystemStatsSnapshot.fromMap({
        'cpu': {
          'percent': 38.4,
          'freq_mhz': 4200,
          'cores_physical': 8,
          'cores_logical': 16,
          'temp_c': null,
        },
        'ram': {'used_gb': 11.2, 'total_gb': 32.0, 'percent': 35.0},
        'gpu': {
          'name': null,
          'usage_percent': null,
          'temp_c': null,
          'vram_used_mb': null,
          'vram_total_mb': null,
        },
        'disk': {
          'drive': r'C:\',
          'used_gb': 450.5,
          'free_gb': 549.5,
          'total_gb': 1000.0,
          'percent': 45.1,
        },
        'network': {'upload_kbps': 256.4, 'download_kbps': 2048.0},
        'uptime_seconds': 93780, // 1d 2h 3m
      });

      expect(snap.cpuPercent, closeTo(38.4, 0.01));
      expect(snap.cpuCoresLogical, equals(16));
      expect(snap.cpuTempC, isNull);
      expect(snap.ramUsedGb, closeTo(11.2, 0.01));
      expect(snap.gpuUsagePercent, isNull);
      expect(snap.gpuName, isNull);
      expect(snap.diskPercent, closeTo(45.1, 0.01));
      expect(snap.formattedUptime, equals('1d 2h 3m'));
      expect(SystemStatsSnapshot.formatNetSpeed(snap.netUploadKbps),
          equals('256.4 KB/s'));
      expect(SystemStatsSnapshot.formatNetSpeed(snap.netDownloadKbps),
          equals('2.00 MB/s'));
    });
  });
}
