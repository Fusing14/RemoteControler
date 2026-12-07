import 'package:test/test.dart';

import 'package:remote_controler_mobile/crypto/key_manager.dart';
import 'package:remote_controler_mobile/services/favorite_apps_service.dart';

void main() {
  group('FavoriteAppsService - Mis Aplicaciones (Win32, Spotify UWP y Webs)',
      () {
    late MemorySecureStorageAdapter storage;
    late FavoriteAppsService service;

    setUp(() {
      storage = MemorySecureStorageAdapter();
      service = FavoriteAppsService(storage: storage);
    });

    test('Añade Spotify UWP, apps Win32 y páginas web aisladas por hostId',
        () async {
      const spotifyUwp = FavoriteApp(
        type: 'app',
        appId: 'uwp_spotify_01',
        name: 'Spotify',
        targetPath:
            r'shell:AppsFolder\SpotifyAB.SpotifyMusic_zpdnekdrzrea0!Spotify',
      );
      const chrome = FavoriteApp(
        type: 'app',
        appId: 'app_chrome_01',
        name: 'Google Chrome',
        targetPath: r'C:\ProgramData\Microsoft\Windows\Start Menu\Chrome.lnk',
      );

      await service.addFavorite('host-A', spotifyUwp);
      await service.addFavorite('host-A', chrome);
      await service.addFavoriteWeb(
        'host-A',
        name: 'YouTube',
        url: 'youtube.com',
      );
      // Duplicado no se repite
      await service.addFavorite('host-A', spotifyUwp);

      final hostAFavs = await service.getFavorites('host-A');
      expect(hostAFavs.length, equals(3));
      expect(hostAFavs[0].name, equals('Spotify'));
      expect(hostAFavs[0].commandId, equals('APP_LAUNCH'));
      expect(
        hostAFavs[0].toLaunchPayload()['target_path'],
        equals(r'shell:AppsFolder\SpotifyAB.SpotifyMusic_zpdnekdrzrea0!Spotify'),
      );

      final webItem = hostAFavs.firstWhere((e) => e.isWeb);
      expect(webItem.name, equals('YouTube'));
      expect(webItem.url, equals('https://youtube.com'));
      expect(webItem.commandId, equals('OPEN_URL'));
      expect(webItem.toLaunchPayload(), equals({'url': 'https://youtube.com'}));

      // Aislamiento por hostId
      expect(await service.getFavorites('host-B'), isEmpty);

      // Persistencia entre instancias
      final reloaded = FavoriteAppsService(storage: storage);
      final persisted = await reloaded.getFavorites('host-A');
      expect(persisted.length, equals(3));

      // Eliminación de web por URL
      final afterRemove =
          await reloaded.removeFavorite('host-A', url: 'https://youtube.com');
      expect(afterRemove.length, equals(2));
    });

    test('toggleFavorite añade y quita correctamente apps UWP y Win32',
        () async {
      const whatsappUwp = FavoriteApp(
        type: 'app',
        appId: 'uwp_whatsapp',
        name: 'WhatsApp',
        targetPath:
            r'shell:AppsFolder\5319275A.WhatsAppDesktop_cv1g1gvanyjgm!App',
      );

      final added = await service.toggleFavorite('pc-1', whatsappUwp);
      expect(added.length, equals(1));
      expect(await service.isFavorite('pc-1', appId: 'uwp_whatsapp'), isTrue);

      final removed = await service.toggleFavorite('pc-1', whatsappUwp);
      expect(removed, isEmpty);
      expect(await service.isFavorite('pc-1', appId: 'uwp_whatsapp'), isFalse);
    });

    test('Rechaza rutas maliciosas y esquemas web peligrosos (Zero-Trust)',
        () async {
      // Rutas de aplicación maliciosas
      expect(
        () => service.addFavorite(
          'pc-1',
          const FavoriteApp(
            appId: 'evil1',
            name: 'Evil',
            targetPath: r'..\..\Windows\System32\cmd.exe',
          ),
        ),
        throwsArgumentError,
      );
      expect(
        () => service.addFavorite(
          'pc-1',
          const FavoriteApp(
            appId: 'evil2',
            name: 'Evil UNC',
            targetPath: r'\\attacker-host\share\run.exe',
          ),
        ),
        throwsArgumentError,
      );
      expect(
        () => service.addFavorite(
          'pc-1',
          const FavoriteApp(
            appId: 'evil3',
            name: 'Evil Shell',
            targetPath: r'C:\app.exe & calc.exe',
          ),
        ),
        throwsArgumentError,
      );
      expect(
        () => service.addFavorite(
          'pc-1',
          const FavoriteApp(
            appId: 'evil4',
            name: 'Evil Var',
            targetPath: r'shell:AppsFolder\$env:USERNAME',
          ),
        ),
        throwsArgumentError,
      );

      // Esquemas de URL peligrosos
      for (final badUrl in [
        'file:///C:/Windows/win.ini',
        'javascript:alert(1)',
        'cmd:/c calc.exe',
        'ms-msdt:/id PCWDiagnostic',
        'https://example.com/with space',
      ]) {
        expect(
          () => service.addFavoriteWeb('pc-1', name: 'Bad', url: badUrl),
          throwsArgumentError,
        );
      }
    });

    test('Reordena accesos rápidos de forma persistente por hostId', () async {
      await service.addFavorite(
        'host-order',
        const FavoriteApp(
          appId: 'app_1',
          name: 'Discord',
          targetPath: r'C:\Apps\Discord.lnk',
        ),
      );
      await service.addFavorite(
        'host-order',
        const FavoriteApp(
          appId: 'app_2',
          name: 'Spotify',
          targetPath: r'shell:AppsFolder\SpotifyAB.SpotifyMusic!Spotify',
        ),
      );
      await service.addFavoriteWeb(
        'host-order',
        name: 'YouTube',
        url: 'youtube.com',
      );

      // Mover YouTube (índice 2) al principio (índice 0)
      final reordered = await service.reorderFavorites('host-order', 2, 0);
      expect(
        reordered.map((e) => e.name).toList(),
        equals(['YouTube', 'Discord', 'Spotify']),
      );

      // Recargar en una nueva instancia para confirmar persistencia real
      final reloaded = FavoriteAppsService(storage: storage);
      final persisted = await reloaded.getFavorites('host-order');
      expect(
        persisted.map((e) => e.name).toList(),
        equals(['YouTube', 'Discord', 'Spotify']),
      );

      // Mover YouTube (0) al final (2)
      final movedEnd = await reloaded.reorderFavorites('host-order', 0, 2);
      expect(
        movedEnd.map((e) => e.name).toList(),
        equals(['Discord', 'Spotify', 'YouTube']),
      );
    });
  });
}
