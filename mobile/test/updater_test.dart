import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:remote_controler_mobile/services/updater_service.dart';

class _TrackingUpdaterPlatformAdapter implements UpdaterPlatformAdapter {
  final String version;
  final String buildNumber;
  final Directory downloadDir;
  String? nextInstallResult;
  int installCalls = 0;
  int openSettingsCalls = 0;
  String? lastInstalledPath;

  _TrackingUpdaterPlatformAdapter({
    required this.version,
    required this.buildNumber,
    required this.downloadDir,
    this.nextInstallResult = 'INSTALL_STARTED',
  });

  @override
  Future<({String version, String buildNumber})> getInstalledVersion() async =>
      (version: version, buildNumber: buildNumber);

  @override
  Future<Directory> getDownloadDirectory() async => downloadDir;

  @override
  Future<String?> installApk(String filePath) async {
    installCalls++;
    lastInstalledPath = filePath;
    return nextInstallResult;
  }

  @override
  Future<void> openInstallPermissionSettings() async {
    openSettingsCalls++;
  }

  @override
  Future<void> showUpdateNotification(UpdateInfo info) async {}
}

void main() {
  group('UpdaterService - isNewerVersion (comparación numérica + build)', () {
    test('Detecta versión mayor superior', () {
      expect(UpdaterService.isNewerVersion('v2.0.0', '1.9.9'), isTrue);
      expect(UpdaterService.isNewerVersion('2.0.0', '1.0.0'), isTrue);
    });

    test('Detecta versión menor superior', () {
      expect(UpdaterService.isNewerVersion('v1.1.0', '1.0.9'), isTrue);
      expect(UpdaterService.isNewerVersion('1.2.0', '1.1.5'), isTrue);
    });

    test(
        'Detecta versión de parche superior de forma numérica (1.0.10 > 1.0.9)',
        () {
      expect(UpdaterService.isNewerVersion('v1.0.1', '1.0.0'), isTrue);
      expect(UpdaterService.isNewerVersion('1.0.10', '1.0.9'), isTrue);
      expect(UpdaterService.isNewerVersion('v1.0.10', '1.0.9'), isTrue);
      expect(UpdaterService.isNewerVersion('v1.0.9', '1.0.10'), isFalse);
    });

    test('Detecta v1.0.45 frente a buildNumber 44 (y evita bucle en 45)', () {
      expect(UpdaterService.extractBuildNumberFromTag('v1.0.45'), equals(45));
      expect(
        UpdaterService.isNewerVersion(
          'v1.0.45',
          '1.0.44',
          currentBuildNumber: '44',
        ),
        isTrue,
      );
      expect(
        UpdaterService.isNewerVersion(
          'v1.0.45',
          '1.0.45',
          currentBuildNumber: '44',
        ),
        isTrue,
      );
      expect(
        UpdaterService.isNewerVersion(
          'v1.0.45',
          '1.0.45',
          currentBuildNumber: '45',
        ),
        isFalse,
      );
      expect(
        UpdaterService.isNewerVersion(
          'v1.0.45',
          '1.0.45',
          currentBuildNumber: '46',
        ),
        isFalse,
      );
    });

    test('Detecta número de build superior con mismo SemVer', () {
      expect(UpdaterService.isNewerVersion('v1.0.0+2', '1.0.0+1'), isTrue);
      expect(UpdaterService.isNewerVersion('1.0.0+15', '1.0.0+2'), isTrue);
    });

    test('Rechaza versiones idénticas o inferiores', () {
      expect(UpdaterService.isNewerVersion('v1.0.0', '1.0.0'), isFalse);
      expect(UpdaterService.isNewerVersion('v1.0.15', '1.0.15'), isFalse);
      expect(UpdaterService.isNewerVersion('1.0.15', '1.0.15'), isFalse);
      expect(UpdaterService.isNewerVersion('1.0.0+1', '1.0.0+1'), isFalse);
      expect(UpdaterService.isNewerVersion('v1.0.0', '1.0.1'), isFalse);
      expect(UpdaterService.isNewerVersion('v1.0.15', '1.0.16'), isFalse);
      expect(UpdaterService.isNewerVersion('1.0.0+1', '1.0.0+2'), isFalse);
      expect(UpdaterService.isNewerVersion('v0.9.0', '1.0.0'), isFalse);
    });

    test('Detecta nueva versión con esquema v1.0.run_number', () {
      expect(UpdaterService.isNewerVersion('v1.0.16', '1.0.15'), isTrue);
      expect(UpdaterService.isNewerVersion('v1.0.20', '1.0.15'), isTrue);
    });

    test('Maneja etiquetas vacías o nulas de forma segura', () {
      expect(UpdaterService.isNewerVersion('', '1.0.0'), isFalse);
      expect(UpdaterService.isNewerVersion('v1.0.0', ''), isFalse);
    });
  });

  group('UpdaterService - GitHub Releases & OTA Flow', () {
    test('Prioriza SecureDeck-v1.0.45.apk y compara contra buildNumber 44',
        () async {
      final mockClient = MockClient((request) async {
        final payload = {
          'tag_name': 'v1.0.45',
          'body': 'Auto-actualización con firma Release verificada.',
          'assets': [
            {
              'name': 'source.zip',
              'browser_download_url': 'https://github.com/archive/v1.0.45.zip',
            },
            {
              'name': 'SecureDeck-v1.0.45.apk',
              'browser_download_url':
                  'https://github.com/Fusing14/RemoteControler/releases/download/v1.0.45/SecureDeck-v1.0.45.apk',
            },
          ],
        };
        return http.Response(json.encode(payload), 200, headers: {
          'content-type': 'application/json',
        });
      });

      final updater = UpdaterService(
        httpClient: mockClient,
        releasesUrl: 'https://api.github.com/mock/releases/latest',
        platformAdapter: const DefaultUpdaterPlatformAdapter(
          version: '1.0.45',
          buildNumber: '44',
        ),
      );

      final info = await updater.checkForUpdate();
      expect(info.hasUpdate, isTrue);
      expect(info.currentVersion, equals('1.0.45+44'));
      expect(info.latestVersion, equals('1.0.45'));
      expect(
        info.downloadUrl,
        equals(
          'https://github.com/Fusing14/RemoteControler/releases/download/v1.0.45/SecureDeck-v1.0.45.apk',
        ),
      );
      expect(
        info.releaseNotes,
        equals('Auto-actualización con firma Release verificada.'),
      );
    });

    test('Parsea release de GitHub con fallback a app-release.apk', () async {
      final mockClient = MockClient((request) async {
        final payload = {
          'tag_name': 'v1.0.1',
          'body': 'Nuevas funciones de seguridad y OTA.',
          'assets': [
            {
              'name': 'app-release.apk',
              'browser_download_url':
                  'https://github.com/releases/download/v1.0.1/app-release.apk',
            },
          ],
        };
        return http.Response(json.encode(payload), 200, headers: {
          'content-type': 'application/json',
        });
      });

      final updater = UpdaterService(
        httpClient: mockClient,
        releasesUrl: 'https://api.github.com/mock/releases/latest',
        platformAdapter: const DefaultUpdaterPlatformAdapter(
          version: '1.0.0',
          buildNumber: '1',
        ),
      );

      final info = await updater.checkForUpdate();
      expect(info.hasUpdate, isTrue);
      expect(info.currentVersion, equals('1.0.0+1'));
      expect(info.latestVersion, equals('1.0.1'));
      expect(
        info.downloadUrl,
        equals('https://github.com/releases/download/v1.0.1/app-release.apk'),
      );
    });

    test('Informa error claro cuando GitHub devuelve 404 (sin releases aún)',
        () async {
      final mockClient = MockClient((_) async => http.Response('{}', 404));
      final updater = UpdaterService(
        httpClient: mockClient,
        releasesUrl: 'https://api.github.com/mock/releases/latest',
      );

      expect(
        () => updater.checkForUpdate(),
        throwsA(
          predicate(
            (e) => e.toString().contains('GitHub Releases'),
          ),
        ),
      );
    });

    test(
        'Descarga APK PKZIP válido en caché, maneja PERMISSION_REQUIRED y permite reintentar sin redescargar',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('securedeck_ota_test_');
      try {
        // Cabecera válida PKZIP (PK\x03\x04) simulando un paquete APK
        final fakeApkBytes = <int>[0x50, 0x4B, 0x03, 0x04, 0x14, 0x00, 0x00];
        final mockClient = MockClient.streaming((request, bodyStream) async {
          return http.StreamedResponse(
            Stream.value(fakeApkBytes),
            200,
            contentLength: fakeApkBytes.length,
          );
        });

        final adapter = _TrackingUpdaterPlatformAdapter(
          version: '1.0.44',
          buildNumber: '44',
          downloadDir: tempDir,
          nextInstallResult: 'PERMISSION_REQUIRED',
        );

        final updater = UpdaterService(
          httpClient: mockClient,
          platformAdapter: adapter,
        );

        final events = await updater
            .startOtaUpdate(
              'https://github.com/Fusing14/RemoteControler/releases/download/v1.0.45/SecureDeck-v1.0.45.apk',
            )
            .toList();

        expect(
          events.last.status,
          equals(OtaStatus.PERMISSION_NOT_GRANTED_ERROR),
        );
        expect(adapter.installCalls, equals(1));
        expect(updater.lastDownloadedApkPath, isNotNull);
        expect(await File(updater.lastDownloadedApkPath!).exists(), isTrue);

        // Tras conceder el permiso en Ajustes, reintentar instalación reutiliza el APK en caché
        await updater.openInstallPermissionSettings();
        expect(adapter.openSettingsCalls, equals(1));

        adapter.nextInstallResult = 'INSTALL_STARTED';
        final retryEvent = await updater.retryInstallLastDownloadedApk();
        expect(retryEvent.status, equals(OtaStatus.INSTALLING));
        expect(adapter.installCalls, equals(2));
      } finally {
        await tempDir.delete(recursive: true);
      }
    });

    test('Rechaza descargas corruptas o HTML que no tienen cabecera APK válida',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('securedeck_ota_bad_');
      try {
        final htmlBytes = utf8.encode('<html><body>Error 502</body></html>');
        final mockClient = MockClient.streaming((request, bodyStream) async {
          return http.StreamedResponse(
            Stream.value(htmlBytes),
            200,
            contentLength: htmlBytes.length,
          );
        });

        final adapter = _TrackingUpdaterPlatformAdapter(
          version: '1.0.44',
          buildNumber: '44',
          downloadDir: tempDir,
        );

        final updater = UpdaterService(
          httpClient: mockClient,
          platformAdapter: adapter,
        );

        final events = await updater
            .startOtaUpdate(
              'https://github.com/Fusing14/RemoteControler/releases/download/v1.0.45/SecureDeck-v1.0.45.apk',
            )
            .toList();

        expect(events.last.status, equals(OtaStatus.INTERNAL_ERROR));
        expect(events.last.value, contains('APK válido'));
        expect(adapter.installCalls, equals(0));
      } finally {
        await tempDir.delete(recursive: true);
      }
    });
  });
}
