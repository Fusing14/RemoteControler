import 'package:test/test.dart';

import 'package:remote_controler_mobile/crypto/key_manager.dart';
import 'package:remote_controler_mobile/services/favorite_apps_service.dart';

void main() {
  group('FavoriteAppsService - Mis Aplicaciones / Acceso Rápido', () {
    late MemorySecureStorageAdapter storage;
    late FavoriteAppsService service;

    setUp(() {
      storage = MemorySecureStorageAdapter();
      service = FavoriteAppsService(storage: storage);
    });

    test('Añade, persiste, deduplica y elimina aplicaciones por hostId',
        () async {
      const chrome = FavoriteApp(
        appId: 'app_chrome_01',
        name: 'Google Chrome',
        targetPath: r'C:\ProgramData\Microsoft\Windows\Start Menu\Chrome.lnk',
      );
      const spotify = FavoriteApp(
        appId: 'app_spotify_02',
        name: 'Spotify',
        targetPath: r'C:\Users\User\AppData\Roaming\Spotify.lnk',
      );

      await service.addFavorite('host-A', chrome);
      await service.addFavorite('host-A', spotify);
      // Re-añadir el mismo appId no debe duplicarlo
      await service.addFavorite('host-A', chrome);

      final hostAFavs = await service.getFavorites('host-A');
      expect(hostAFavs.length, equals(2));
      expect(hostAFavs.first.name, equals('Google Chrome'));

      // Otro host tiene su propia lista aislada
      final hostBFavs = await service.getFavorites('host-B');
      expect(hostBFavs, isEmpty);

      // Verificar persistencia creando una nueva instancia del servicio sobre el mismo storage
      final reloadedService = FavoriteAppsService(storage: storage);
      final persisted = await reloadedService.getFavorites('host-A');
      expect(persisted.length, equals(2));
      expect(
        await reloadedService.isFavorite('host-A', appId: 'app_chrome_01'),
        isTrue,
      );

      // Eliminar una app
      final afterRemove =
          await reloadedService.removeFavorite('host-A', appId: 'app_chrome_01');
      expect(afterRemove.length, equals(1));
      expect(afterRemove.first.name, equals('Spotify'));
    });

    test('toggleFavorite añade si no existe y quita si ya existe', () async {
      const vscode = FavoriteApp(
        appId: 'app_vscode',
        name: 'Visual Studio Code',
        targetPath: r'C:\Users\User\VSCode.lnk',
      );

      final added = await service.toggleFavorite('pc-1', vscode);
      expect(added.length, equals(1));
      expect(await service.isFavorite('pc-1', appId: 'app_vscode'), isTrue);

      final removed = await service.toggleFavorite('pc-1', vscode);
      expect(removed, isEmpty);
      expect(await service.isFavorite('pc-1', appId: 'app_vscode'), isFalse);
    });

    test('Genera payload compatible con el contrato Zero-Trust APP_LAUNCH', () {
      const app = FavoriteApp(
        appId: 'app_1234',
        name: 'Discord',
        targetPath: r'C:\Users\User\Discord.lnk',
      );

      final payload = app.toLaunchPayload();
      expect(payload['platform'], equals('SYSTEM'));
      expect(payload['app_id'], equals('app_1234'));
      expect(payload['target_path'], equals(r'C:\Users\User\Discord.lnk'));
    });

    test('Rechaza rutas inseguras (Path Traversal, UNC y metacaracteres)',
        () async {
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
            name: 'Script',
            targetPath: r'C:\script.bat',
          ),
        ),
        throwsArgumentError,
      );
    });
  });
}
