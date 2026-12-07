import 'package:test/test.dart';

import 'package:remote_controler_mobile/crypto/key_manager.dart';
import 'package:remote_controler_mobile/protocol/remote_models.dart';
import 'package:remote_controler_mobile/services/wallpaper_service.dart';
import 'package:remote_controler_mobile/ui/utils/brand_catalog.dart';

class _InMemoryStorage implements SecureStorageAdapter {
  final Map<String, String> _store = {};

  @override
  Future<void> delete(String key) async {
    _store.remove(key);
  }

  @override
  Future<String?> read(String key) async => _store[key];

  @override
  Future<void> write(String key, String value) async {
    _store[key] = value;
  }
}

void main() {
  group('BrandCatalog (Iconos de Marca Oficiales)', () {
    test(
        'Identifica marcas populares por nombre y por URL con colores oficiales',
        () {
      final yt = BrandCatalog.resolve(
        name: 'YouTube',
        url: 'https://www.youtube.com',
        isWeb: true,
      );
      expect(yt.id, equals(BrandId.youtube));
      expect(yt.primaryColorHex, equals(0xFFFF0000));
      expect(yt.isKnownBrand, isTrue);

      final spotify = BrandCatalog.resolve(name: 'Spotify');
      expect(spotify.id, equals(BrandId.spotify));
      expect(spotify.primaryColorHex, equals(0xFF1DB954));

      final discord = BrandCatalog.resolve(
        name: 'Mi Servidor',
        url: 'https://discord.com/app',
        isWeb: true,
      );
      expect(discord.id, equals(BrandId.discord));
      expect(discord.primaryColorHex, equals(0xFF5865F2));

      final steam = BrandCatalog.resolve(name: 'Steam');
      expect(steam.id, equals(BrandId.steam));

      final vscode = BrandCatalog.resolve(
        name: 'Visual Studio Code',
        targetPath:
            r'C:\Users\User\AppData\Local\Programs\Microsoft VS Code\Code.exe',
      );
      expect(vscode.id, equals(BrandId.vsCode));

      final chatgpt = BrandCatalog.resolve(
        name: 'ChatGPT',
        url: 'https://chatgpt.com',
        isWeb: true,
      );
      expect(chatgpt.id, equals(BrandId.chatgpt));

      final whatsapp = BrandCatalog.resolve(name: 'WhatsApp Web');
      expect(whatsapp.id, equals(BrandId.whatsapp));
    });

    test(
        'Genera monograma limpio y color determinista para apps/webs desconocidas',
        () {
      final customApp = BrandCatalog.resolve(
        name: 'Mi Herramienta',
        targetPath: r'C:\Tools\custom.exe',
        isWeb: false,
      );
      expect(customApp.id, equals(BrandId.genericApp));
      expect(customApp.isKnownBrand, isFalse);
      expect(customApp.monogram, equals('MH'));

      final customWeb = BrandCatalog.resolve(
        name: 'Intranet',
        url: 'https://intranet.local',
        isWeb: true,
      );
      expect(customWeb.id, equals(BrandId.genericWeb));
      expect(customWeb.isKnownBrand, isFalse);
      expect(customWeb.monogram, equals('IN'));
    });
  });

  group('WallpaperService (Fondo de Pantalla Personalizado)', () {
    test(
        'Devuelve configuración por defecto y persiste ruta + opacidad + blur acotados',
        () async {
      final storage = _InMemoryStorage();
      final service = WallpaperService(storage: storage);

      final initial = await service.loadConfig();
      expect(initial.hasCustomWallpaper, isFalse);
      expect(initial.dimOpacity, closeTo(0.68, 0.001));
      expect(initial.blurSigma, equals(0.0));

      final updated = await service.setWallpaperPath('/app/docs/wp_1.jpg');
      expect(updated.hasCustomWallpaper, isTrue);
      expect(updated.imagePath, equals('/app/docs/wp_1.jpg'));

      final dimmed = await service.setDimOpacity(1.5); // Debe acotarse a 0.92
      expect(dimmed.dimOpacity, closeTo(0.92, 0.001));

      final blurred = await service.setBlurSigma(25.0); // Debe acotarse a 12.0
      expect(blurred.blurSigma, closeTo(12.0, 0.001));

      final reloaded = await service.loadConfig();
      expect(reloaded.imagePath, equals('/app/docs/wp_1.jpg'));
      expect(reloaded.dimOpacity, closeTo(0.92, 0.001));
      expect(reloaded.blurSigma, closeTo(12.0, 0.001));

      final reset = await service.resetWallpaper();
      expect(reset.hasCustomWallpaper, isFalse);
      expect((await service.loadConfig()).hasCustomWallpaper, isFalse);
    });

    test('Rechaza ruta vacía', () async {
      final service = WallpaperService(storage: _InMemoryStorage());
      expect(() => service.setWallpaperPath('   '), throwsArgumentError);
    });

    test(
        'Optimización de rendimiento: umbral blur >= 0.5 y cálculo seguro de cacheWidth',
        () {
      expect(const WallpaperConfig(blurSigma: 0.0).hasActiveBlur, isFalse);
      expect(const WallpaperConfig(blurSigma: 0.4).hasActiveBlur, isFalse);
      expect(const WallpaperConfig(blurSigma: 0.5).hasActiveBlur, isTrue);
      expect(const WallpaperConfig(blurSigma: 12.0).hasActiveBlur, isTrue);

      // Escalado por DPR acotado a maxImageDimension (1440px)
      expect(
        WallpaperConfig.computeCacheDimension(400, 3.0),
        equals(1200),
      );
      expect(
        WallpaperConfig.computeCacheDimension(1080, 3.0),
        equals(WallpaperConfig.maxImageDimension),
      );
      expect(
        WallpaperConfig.computeCacheDimension(double.nan, 2.0),
        equals(720),
      );
      expect(
        WallpaperConfig.computeCacheDimension(20, 1.0),
        equals(128),
      );
    });
  });

  group(
      'DiscordStatusSnapshot y DiscordIncomingCall (Regla estricta de llamada)',
      () {
    test(
        'Banner de llamada entrante permanece inactivo cuando no hay llamada real',
        () {
      final snap = DiscordStatusSnapshot.fromMap({
        'discord_running': true,
        'rpc_connected': true,
        'rpc_configured': true,
        'mute': false,
        'deaf': false,
        'in_voice_channel': true,
        'channel_name': 'Escuadra Gaming',
        'channel_id': '1001',
        'participants': [
          {
            'id': 'u1',
            'name': 'Laura',
            'speaking': true,
            'muted': false,
            'deafened': false,
          },
          {
            'id': 'u2',
            'name': 'Diego',
            'speaking': false,
            'muted': true,
            'deafened': true,
          },
        ],
        'incoming_call': {'active': false, 'caller_name': null},
      });

      expect(snap.discordRunning, isTrue);
      expect(snap.rpcConnected, isTrue);
      expect(snap.inVoiceChannel, isTrue);
      expect(snap.channelName, equals('Escuadra Gaming'));
      expect(snap.participants.length, equals(2));
      expect(snap.participants[0].speaking, isTrue);
      expect(snap.participants[1].muted, isTrue);
      expect(snap.participants[1].deafened, isTrue);
      expect(snap.incomingCall.active, isFalse);
    });

    test(
        'Banner de llamada entrante se activa SOLO cuando active == true y hay caller/canal',
        () {
      final inactiveMissingCaller = DiscordIncomingCall.fromMap({
        'active': true,
      });
      expect(inactiveMissingCaller.active, isFalse);

      final activeCall = DiscordIncomingCall.fromMap({
        'active': true,
        'caller_name': 'Sofía',
        'channel_id': 'dm-999',
      });
      expect(activeCall.active, isTrue);
      expect(activeCall.callerName, equals('Sofía'));
      expect(activeCall.channelId, equals('dm-999'));
    });

    test(
        'Tolera IDs numéricos/nulos y copyWith aplica actualizaciones optimistas limpias',
        () {
      final snap = DiscordStatusSnapshot.fromMap({
        'discord_running': true,
        'rpc_connected': true,
        'rpc_configured': true,
        'mute': false,
        'deaf': false,
        'in_voice_channel': true,
        'channel_name': 'Sala 1',
        'channel_id': 987654321,
        'participants': [
          {
            'id': 101,
            'name': 'Ana',
            'speaking': true,
            'muted': false,
            'deafened': false,
          },
        ],
        'incoming_call': {
          'active': true,
          'caller_name': 'Carlos',
          'channel_id': 555666,
        },
      });

      expect(snap.channelId, equals('987654321'));
      expect(snap.participants.first.id, equals('101'));
      expect(snap.incomingCall.channelId, equals('555666'));

      final deafened = snap.copyWith(deafened: true, muted: true);
      expect(deafened.deafened, isTrue);
      expect(deafened.muted, isTrue);
      expect(deafened.channelName, equals('Sala 1'));

      final disconnected = deafened.copyWith(
        inVoiceChannel: false,
        clearChannelName: true,
        clearChannelId: true,
        participants: const [],
        incomingCall: DiscordIncomingCall.inactive,
      );
      expect(disconnected.inVoiceChannel, isFalse);
      expect(disconnected.channelName, isNull);
      expect(disconnected.channelId, isNull);
      expect(disconnected.participants, isEmpty);
      expect(disconnected.incomingCall.active, isFalse);
    });

    test(
        'Parsea stream_config, stream_windows y audio avanzado (noise/echo) con defaults seguros',
        () {
      // Defaults cuando el host no envía stream_config / stream_windows
      final defaultSnap = DiscordStatusSnapshot.fromMap({
        'discord_running': false,
      });
      expect(defaultSnap.streamConfig.streamHotkey, equals('ctrl+shift+f9'));
      expect(defaultSnap.streamConfig.formattedHotkey, equals('Ctrl+Shift+F9'));
      expect(defaultSnap.streamConfig.preferredQuality, equals('1080p'));
      expect(defaultSnap.streamConfig.preferredFps, equals(60));
      expect(defaultSnap.streamConfig.streamAudio, isTrue);
      expect(defaultSnap.streamWindows, isEmpty);
      expect(defaultSnap.noiseSuppression, isTrue);
      expect(defaultSnap.echoCancellation, isTrue);

      // Parseo completo desde respuesta real del Host
      final fullSnap = DiscordStatusSnapshot.fromMap({
        'discord_running': true,
        'rpc_connected': true,
        'rpc_configured': true,
        'mute': false,
        'deaf': false,
        'noise_suppression': false,
        'echo_cancellation': true,
        'in_voice_channel': true,
        'stream_config': {
          'stream_hotkey': 'alt+f10',
          'preferred_quality': 'source',
          'preferred_fps': 30,
          'stream_audio': false,
        },
        'stream_windows': [
          {
            'pid': 4242,
            'title': 'Counter-Strike 2',
            'process_name': 'cs2.exe',
          },
          {
            'pid': 0, // inválido -> debe filtrarse
            'title': 'Ignorar',
            'process_name': 'bad.exe',
          },
        ],
      });

      expect(fullSnap.noiseSuppression, isFalse);
      expect(fullSnap.echoCancellation, isTrue);
      expect(fullSnap.streamConfig.streamHotkey, equals('alt+f10'));
      expect(fullSnap.streamConfig.formattedHotkey, equals('Alt+F10'));
      expect(fullSnap.streamConfig.qualityLabel, equals('Fuente'));
      expect(fullSnap.streamConfig.preferredFps, equals(30));
      expect(fullSnap.streamConfig.streamAudio, isFalse);
      expect(fullSnap.streamWindows.length, equals(1));
      expect(fullSnap.streamWindows.first.pid, equals(4242));
      expect(fullSnap.streamWindows.first.shortProcessName, equals('cs2'));

      expect(
        DiscordStatusSnapshot.allowedActions,
        containsAll([
          'toggle_stream',
          'focus_discord',
          'set_stream_config',
          'toggle_noise_suppression',
          'toggle_echo_cancellation',
        ]),
      );
    });

    test(
        'Deduplica stream_windows por PID y resuelve selección válida ante ventanas cambiantes',
        () {
      // Lista con PIDs duplicados y PIDs inválidos (0 / negativos)
      final snap1 = DiscordStatusSnapshot.fromMap({
        'discord_running': true,
        'rpc_connected': true,
        'in_voice_channel': true,
        'stream_windows': [
          {'pid': 4242, 'title': 'Chrome - Pestaña 1', 'process_name': 'chrome.exe'},
          {'pid': 4242, 'title': 'Chrome - Pestaña 2', 'process_name': 'chrome.exe'},
          {'pid': 7777, 'title': 'Valorant', 'process_name': 'VALORANT.exe'},
          {'pid': 0, 'title': 'Inválida', 'process_name': 'bad.exe'},
          {'pid': -3, 'title': 'Negativa', 'process_name': 'neg.exe'},
        ],
      });

      expect(snap1.streamWindows.length, equals(2));
      expect(snap1.streamWindows.map((w) => w.pid).toList(), equals([4242, 7777]));

      // Selección válida cuando el PID existe en la lista actual
      final selected = DiscordStreamWindow.resolveValidSelection(
        snap1.streamWindows,
        7777,
      );
      expect(selected, isNotNull);
      expect(selected!.pid, equals(7777));
      expect(selected.title, equals('Valorant'));

      // Si la ventana desaparece en el siguiente poll, vuelve de forma segura a null ("Ventana activa actual")
      final snap2 = DiscordStatusSnapshot.fromMap({
        'discord_running': true,
        'rpc_connected': true,
        'in_voice_channel': true,
        'stream_windows': [
          {'pid': 4242, 'title': 'Chrome - Pestaña 1', 'process_name': 'chrome.exe'},
        ],
      });
      final afterClose = DiscordStreamWindow.resolveValidSelection(
        snap2.streamWindows,
        7777,
      );
      expect(afterClose, isNull);

      // Con lista vacía o selección nula, siempre retorna null sin lanzar excepciones
      expect(DiscordStreamWindow.resolveValidSelection(const [], 4242), isNull);
      expect(
        DiscordStreamWindow.resolveValidSelection(snap2.streamWindows, null),
        isNull,
      );
    });
  });
}
