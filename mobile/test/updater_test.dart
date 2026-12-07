import 'dart:convert';
import 'dart:io';
import 'package:cryptography/cryptography.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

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

Future<String> _sha256Hex(List<int> bytes) async {
  final digest = await Sha256().hash(bytes);
  return digest.bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

void main() {
  group('UpdaterService - isNewerVersion y Anti-Downgrade', () {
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

    test('Detecta v1.0.45 frente a buildNumber 44 y bloquea 45/46 (anti-downgrade)',
        () {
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
      // Incluso si el SemVer instalado parece 1.0.0, buildNumber 50 bloquea v1.0.45
      expect(
        UpdaterService.isNewerVersion(
          'v1.0.45',
          '1.0.0',
          currentBuildNumber: '50',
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

    test('Maneja etiquetas vacías de forma segura', () {
      expect(UpdaterService.isNewerVersion('', '1.0.0'), isFalse);
      expect(UpdaterService.isNewerVersion('v1.0.0', ''), isFalse);
    });
  });

  group('UpdaterService - Whitelist HTTPS Zero-Trust y Parser SHA-256', () {
    test('Acepta únicamente dominios HTTPS oficiales de GitHub', () {
      expect(
        UpdaterService.isTrustedOtaUrl(
          'https://api.github.com/repos/Fusing14/RemoteControler/releases/latest',
        ),
        isTrue,
      );
      expect(
        UpdaterService.isTrustedOtaUrl(
          'https://github.com/Fusing14/RemoteControler/releases/download/v1.0.45/SecureDeck-v1.0.45.apk',
        ),
        isTrue,
      );
      expect(
        UpdaterService.isTrustedOtaUrl(
          'https://objects.githubusercontent.com/github-production-release-asset/SecureDeck-v1.0.45.apk',
        ),
        isTrue,
      );

      // Rechazar HTTP en texto plano, dominios ajenos, sufijos falsos, puertos raros y userInfo
      expect(
        UpdaterService.isTrustedOtaUrl(
          'http://github.com/Fusing14/RemoteControler/releases/download/v1.0.45/SecureDeck-v1.0.45.apk',
        ),
        isFalse,
      );
      expect(
        UpdaterService.isTrustedOtaUrl(
          'https://evil.example.com/SecureDeck-v1.0.45.apk',
        ),
        isFalse,
      );
      expect(
        UpdaterService.isTrustedOtaUrl(
          'https://github.com.evil.com/SecureDeck-v1.0.45.apk',
        ),
        isFalse,
      );
      expect(
        UpdaterService.isTrustedOtaUrl(
          'https://github.com@evil.com/SecureDeck-v1.0.45.apk',
        ),
        isFalse,
      );
      expect(
        UpdaterService.isTrustedOtaUrl(
          'https://github.com:8443/SecureDeck-v1.0.45.apk',
        ),
        isFalse,
      );
      expect(
        UpdaterService.isTrustedOtaUrl(
          'https://raw.githubusercontent.com/user/repo/main/app.apk',
        ),
        isFalse,
      );
    });

    test('Parsea correctamente formato estándar "<hash>  <filename>" y rechaza nombres ajenos',
        () {
      const sampleHash =
          '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
      expect(
        UpdaterService.parseSha256Checksum(
          '$sampleHash  SecureDeck-v1.0.45.apk\n',
          expectedApkFilename: 'SecureDeck-v1.0.45.apk',
        ),
        equals(sampleHash),
      );
      expect(
        UpdaterService.parseSha256Checksum(
          '$sampleHash  otro_archivo.apk\n',
          expectedApkFilename: 'SecureDeck-v1.0.45.apk',
        ),
        isNull,
      );
      expect(
        UpdaterService.parseSha256Checksum('not-a-valid-sha256'),
        isNull,
      );
    });

    test('checkForUpdate rechaza URL de API fuera de la whitelist sin hacer red',
        () async {
      var networkCalls = 0;
      final mockClient = MockClient((_) async {
        networkCalls++;
        return http.Response('{}', 200);
      });
      final updater = UpdaterService(
        httpClient: mockClient,
        releasesUrl: 'https://evil.attacker.invalid/releases/latest',
      );

      await expectLater(
        updater.checkForUpdate(),
        throwsA(isA<OtaSecurityException>()),
      );
      expect(networkCalls, equals(0));
    });
  });

  group('UpdaterService - GitHub Releases, SHA-256, Anti-Downgrade y Caché', () {
    test(
        'Prioriza SecureDeck-v1.0.45.apk + .sha256 y compara contra buildNumber 44',
        () async {
      final mockClient = MockClient((request) async {
        final payload = {
          'tag_name': 'v1.0.45',
          'body': 'Auto-actualización con firma Release y SHA-256 verificados.',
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
            {
              'name': 'SecureDeck-v1.0.45.apk.sha256',
              'browser_download_url':
                  'https://github.com/Fusing14/RemoteControler/releases/download/v1.0.45/SecureDeck-v1.0.45.apk.sha256',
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
      expect(info.remoteBuildNumber, equals(45));
      expect(
        info.downloadUrl,
        equals(
          'https://github.com/Fusing14/RemoteControler/releases/download/v1.0.45/SecureDeck-v1.0.45.apk',
        ),
      );
      expect(
        info.sha256Url,
        equals(
          'https://github.com/Fusing14/RemoteControler/releases/download/v1.0.45/SecureDeck-v1.0.45.apk.sha256',
        ),
      );
    });

    test('Parsea release de GitHub con fallback a app-release.apk (build 2 > 1)',
        () async {
      final mockClient = MockClient((request) async {
        final payload = {
          'tag_name': 'v1.0.2',
          'body': 'Nuevas funciones de seguridad y OTA.',
          'assets': [
            {
              'name': 'app-release.apk',
              'browser_download_url':
                  'https://github.com/releases/download/v1.0.2/app-release.apk',
            },
            {
              'name': 'app-release.apk.sha256',
              'browser_download_url':
                  'https://github.com/releases/download/v1.0.2/app-release.apk.sha256',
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
      expect(info.latestVersion, equals('1.0.2'));
      expect(info.remoteBuildNumber, equals(2));
      expect(
        info.downloadUrl,
        equals('https://github.com/releases/download/v1.0.2/app-release.apk'),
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
        'Verificación SHA-256 correcta (con redirect HTTPS a objects.githubusercontent.com), PERMISSION_REQUIRED y reintento seguro',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('securedeck_ota_ok_');
      try {
        // Sembrar un APK obsoleto previo para verificar limpieza automática de caché
        final staleApk = File('${tempDir.path}${Platform.pathSeparator}old.apk');
        await staleApk.writeAsBytes([0x50, 0x4B, 0x03, 0x04, 0x01]);
        final unrelatedFile =
            File('${tempDir.path}${Platform.pathSeparator}keep.txt');
        await unrelatedFile.writeAsString('preserve');

        final fakeApkBytes = <int>[
          0x50,
          0x4B,
          0x03,
          0x04,
          0x14,
          0x00,
          0x08,
          0x08,
          0x42,
          0x99,
        ];
        final expectedHash = await _sha256Hex(fakeApkBytes);
        final shaContent = '$expectedHash  SecureDeck-v1.0.45.apk\n';

        final mockClient = MockClient.streaming((request, bodyStream) async {
          final url = request.url.toString();
          if (url.endsWith('.sha256')) {
            final bytes = utf8.encode(shaContent);
            return http.StreamedResponse(
              Stream.value(bytes),
              200,
              contentLength: bytes.length,
            );
          }
          if (request.url.host == 'github.com') {
            return http.StreamedResponse(
              const Stream.empty(),
              302,
              headers: {
                'location':
                    'https://objects.githubusercontent.com/assets/SecureDeck-v1.0.45.apk',
              },
            );
          }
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
              sha256Url:
                  'https://github.com/Fusing14/RemoteControler/releases/download/v1.0.45/SecureDeck-v1.0.45.apk.sha256',
              remoteBuildNumber: 45,
            )
            .toList();

        expect(await staleApk.exists(), isFalse);
        expect(await unrelatedFile.exists(), isTrue);
        expect(
          events.any((e) => e.status == OtaStatus.VERIFYING),
          isTrue,
        );
        expect(
          events.last.status,
          equals(OtaStatus.PERMISSION_NOT_GRANTED_ERROR),
        );
        expect(adapter.installCalls, equals(1));
        expect(updater.lastDownloadedApkPath, isNotNull);
        expect(updater.lastVerifiedSha256, equals(expectedHash));
        expect(await File(updater.lastDownloadedApkPath!).exists(), isTrue);

        // Tras conceder el permiso en Ajustes, reintentar revalida SHA-256 y abre el instalador
        await updater.openInstallPermissionSettings();
        expect(adapter.openSettingsCalls, equals(1));

        adapter.nextInstallResult = 'INSTALL_STARTED';
        final retryEvent = await updater.retryInstallLastDownloadedApk();
        expect(retryEvent.status, equals(OtaStatus.INSTALLING));
        expect(adapter.installCalls, equals(2));

        // Si el APK en caché es manipulado antes de otro reintento, debe bloquearse y eliminarse
        await File(updater.lastDownloadedApkPath!).writeAsBytes(
          <int>[0x50, 0x4B, 0x03, 0x04, 0xFF, 0xFF],
        );
        final tamperedRetry = await updater.retryInstallLastDownloadedApk();
        expect(tamperedRetry.status, equals(OtaStatus.INTERNAL_ERROR));
        expect(tamperedRetry.value, contains('SHA-256'));
        expect(adapter.installCalls, equals(2));
        expect(updater.lastDownloadedApkPath, isNull);
      } finally {
        await tempDir.delete(recursive: true);
      }
    });

    test(
        'Rechaza APK con SHA-256 inválido, elimina el archivo del disco y jamás invoca FileProvider',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('securedeck_ota_badsha_');
      try {
        final fakeApkBytes = <int>[0x50, 0x4B, 0x03, 0x04, 0x10, 0x20, 0x30];
        const wrongHash =
            'ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff';

        final mockClient = MockClient.streaming((request, bodyStream) async {
          if (request.url.path.endsWith('.sha256')) {
            final bytes = utf8.encode('$wrongHash  SecureDeck-v1.0.45.apk\n');
            return http.StreamedResponse(
              Stream.value(bytes),
              200,
              contentLength: bytes.length,
            );
          }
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
        );

        final updater = UpdaterService(
          httpClient: mockClient,
          platformAdapter: adapter,
        );

        final events = await updater
            .startOtaUpdate(
              'https://github.com/Fusing14/RemoteControler/releases/download/v1.0.45/SecureDeck-v1.0.45.apk',
              remoteBuildNumber: 45,
            )
            .toList();

        expect(events.last.status, equals(OtaStatus.INTERNAL_ERROR));
        expect(events.last.value, contains('SHA-256'));
        expect(adapter.installCalls, equals(0));
        expect(updater.lastDownloadedApkPath, isNull);

        // Ningún .apk ni .apk.part debe permanecer en disco tras fallo de integridad
        final remaining = await tempDir.list().toList();
        expect(remaining, isEmpty);
      } finally {
        await tempDir.delete(recursive: true);
      }
    });

    test(
        'Rechaza URLs fuera de la whitelist (http://, dominio externo y redirección maliciosa)',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('securedeck_ota_wl_');
      try {
        var httpRequests = 0;
        final mockClient = MockClient.streaming((request, bodyStream) async {
          httpRequests++;
          if (request.url.path.endsWith('.sha256')) {
            final bytes = utf8.encode(
              '${'a' * 64}  SecureDeck-v1.0.45.apk\n',
            );
            return http.StreamedResponse(
              Stream.value(bytes),
              200,
              contentLength: bytes.length,
            );
          }
          // Simular redirección maliciosa hacia dominio no autorizado
          return http.StreamedResponse(
            const Stream.empty(),
            302,
            headers: {
              'location': 'https://evil-cdn.attacker.com/SecureDeck-v1.0.45.apk',
            },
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

        // 1. HTTP inseguro
        final httpEvents = await updater
            .startOtaUpdate(
              'http://github.com/Fusing14/RemoteControler/releases/download/v1.0.45/SecureDeck-v1.0.45.apk',
              remoteBuildNumber: 45,
            )
            .toList();
        expect(httpEvents.last.status, equals(OtaStatus.INTERNAL_ERROR));
        expect(httpRequests, equals(0));
        expect(adapter.installCalls, equals(0));

        // 2. Host ajeno HTTPS
        final foreignEvents = await updater
            .startOtaUpdate(
              'https://downloads.evil.com/SecureDeck-v1.0.45.apk',
              remoteBuildNumber: 45,
            )
            .toList();
        expect(foreignEvents.last.status, equals(OtaStatus.INTERNAL_ERROR));
        expect(httpRequests, equals(0));
        expect(adapter.installCalls, equals(0));

        // 3. Redirección 302 hacia dominio fuera de whitelist
        final redirectEvents = await updater
            .startOtaUpdate(
              'https://github.com/Fusing14/RemoteControler/releases/download/v1.0.45/SecureDeck-v1.0.45.apk',
              remoteBuildNumber: 45,
            )
            .toList();
        expect(redirectEvents.last.status, equals(OtaStatus.INTERNAL_ERROR));
        expect(redirectEvents.last.value, contains('Redirección bloqueada'));
        expect(adapter.installCalls, equals(0));
      } finally {
        await tempDir.delete(recursive: true);
      }
    });

    test(
        'Protección anti-downgrade estricta impide descargar si remoteBuildNumber <= installedBuildNumber',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('securedeck_ota_dg_');
      try {
        var networkCalls = 0;
        final mockClient = MockClient.streaming((request, bodyStream) async {
          networkCalls++;
          return http.StreamedResponse(const Stream.empty(), 200);
        });

        final adapter = _TrackingUpdaterPlatformAdapter(
          version: '1.0.45',
          buildNumber: '45',
          downloadDir: tempDir,
        );
        final updater = UpdaterService(
          httpClient: mockClient,
          platformAdapter: adapter,
        );

        // Mismo build (45 <= 45)
        final sameEvents = await updater
            .startOtaUpdate(
              'https://github.com/Fusing14/RemoteControler/releases/download/v1.0.45/SecureDeck-v1.0.45.apk',
            )
            .toList();
        expect(sameEvents.last.status, equals(OtaStatus.INTERNAL_ERROR));
        expect(sameEvents.last.value, contains('anti-downgrade'));

        // Build inferior (44 < 45)
        final lowerEvents = await updater
            .startOtaUpdate(
              'https://github.com/Fusing14/RemoteControler/releases/download/v1.0.44/SecureDeck-v1.0.44.apk',
              remoteBuildNumber: 44,
            )
            .toList();
        expect(lowerEvents.last.status, equals(OtaStatus.INTERNAL_ERROR));
        expect(lowerEvents.last.value, contains('anti-downgrade'));

        expect(networkCalls, equals(0));
        expect(adapter.installCalls, equals(0));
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
        final htmlHash = await _sha256Hex(htmlBytes);
        final mockClient = MockClient.streaming((request, bodyStream) async {
          if (request.url.path.endsWith('.sha256')) {
            final bytes = utf8.encode('$htmlHash  SecureDeck-v1.0.45.apk\n');
            return http.StreamedResponse(
              Stream.value(bytes),
              200,
              contentLength: bytes.length,
            );
          }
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
              remoteBuildNumber: 45,
            )
            .toList();

        expect(events.last.status, equals(OtaStatus.INTERNAL_ERROR));
        expect(events.last.value, contains('APK válido'));
        expect(adapter.installCalls, equals(0));
        expect(await tempDir.list().toList(), isEmpty);
      } finally {
        await tempDir.delete(recursive: true);
      }
    });
  });
}
