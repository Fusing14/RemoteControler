/// Servicio de actualización automática dentro de la app (In-App OTA Updater).
/// Consulta los releases públicos de GitHub, descarga el APK en streaming al
/// directorio temporal/caché de la app y ejecuta la instalación nativa controlada
/// mediante UpdaterPlatformAdapter + Android FileProvider.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;

/// Estados posibles durante el proceso de actualización OTA.
enum OtaStatus {
  DOWNLOADING,
  INSTALLING,
  ALREADY_RUNNING_ERROR,
  PERMISSION_NOT_GRANTED_ERROR,
  INTERNAL_ERROR,
}

/// Evento emitido durante la descarga e instalación del APK.
class OtaEvent {
  final OtaStatus status;
  final String? value;

  const OtaEvent(this.status, [this.value]);
}

class UpdateInfo {
  final bool hasUpdate;
  final String currentVersion;
  final String latestVersion;
  final String? downloadUrl;
  final String? releaseNotes;

  const UpdateInfo({
    required this.hasUpdate,
    required this.currentVersion,
    required this.latestVersion,
    this.downloadUrl,
    this.releaseNotes,
  });
}

/// Contrato de plataforma para desacoplar UpdaterService de plugins de Flutter
/// y permitir pruebas unitarias en Dart puro sin depender del binario de Flutter.
abstract class UpdaterPlatformAdapter {
  Future<({String version, String buildNumber})> getInstalledVersion();
  Future<Directory> getDownloadDirectory();
  Future<String?> installApk(String filePath);
  Future<void> openInstallPermissionSettings();
  Future<void> showUpdateNotification(UpdateInfo info);
}

/// Implementación por defecto sin dependencias de plugins nativos (para tests y CLI).
class DefaultUpdaterPlatformAdapter implements UpdaterPlatformAdapter {
  final String version;
  final String buildNumber;
  final String? installResult;
  final Directory? downloadDirectory;

  const DefaultUpdaterPlatformAdapter({
    this.version = '1.0.0',
    this.buildNumber = '1',
    this.installResult = 'INSTALL_STARTED',
    this.downloadDirectory,
  });

  @override
  Future<({String version, String buildNumber})> getInstalledVersion() async {
    return (version: version, buildNumber: buildNumber);
  }

  @override
  Future<Directory> getDownloadDirectory() async {
    return downloadDirectory ?? Directory.systemTemp;
  }

  @override
  Future<String?> installApk(String filePath) async {
    return installResult;
  }

  @override
  Future<void> openInstallPermissionSettings() async {}

  @override
  Future<void> showUpdateNotification(UpdateInfo info) async {}
}

class UpdaterService {
  static const String _defaultReleasesUrl =
      'https://api.github.com/repos/Fusing14/RemoteControler/releases/latest';

  final http.Client _httpClient;
  final String _releasesUrl;
  final UpdaterPlatformAdapter _platformAdapter;
  bool _isUpdating = false;
  String? _lastDownloadedApkPath;

  UpdaterService({
    http.Client? httpClient,
    String? releasesUrl,
    UpdaterPlatformAdapter? platformAdapter,
  })  : _httpClient = httpClient ?? http.Client(),
        _releasesUrl = releasesUrl ?? _defaultReleasesUrl,
        _platformAdapter =
            platformAdapter ?? const DefaultUpdaterPlatformAdapter();

  /// Ruta del último APK descargado en caché (útil para reintentar tras conceder permisos).
  String? get lastDownloadedApkPath => _lastDownloadedApkPath;

  /// Abre los ajustes de Android para permitir "Instalar aplicaciones desconocidas".
  Future<void> openInstallPermissionSettings() async {
    await _platformAdapter.openInstallPermissionSettings();
  }

  /// Muestra una notificación nativa en el sistema informando de la actualización disponible.
  Future<void> showUpdateNotification(UpdateInfo info) async {
    if (!info.hasUpdate) return;
    await _platformAdapter.showUpdateNotification(info);
  }

  /// Consulta la versión instalada y la compara numéricamente con la última Release de GitHub.
  Future<UpdateInfo> checkForUpdate() async {
    final packageInfo = await _platformAdapter.getInstalledVersion();
    final currentVersion = packageInfo.version.trim();
    final currentBuild = packageInfo.buildNumber.trim();
    final fullCurrent = currentBuild.isNotEmpty
        ? '$currentVersion+$currentBuild'
        : currentVersion;

    http.Response response;
    try {
      response = await _httpClient.get(
        Uri.parse(_releasesUrl),
        headers: {
          'Accept': 'application/vnd.github+json',
          'User-Agent': 'SecureDeck-App',
        },
      ).timeout(const Duration(seconds: 12));
    } on TimeoutException {
      throw Exception(
        'Tiempo de espera agotado al conectar con GitHub Releases. Revisa tu conexión.',
      );
    } on SocketException {
      throw Exception(
        'Sin conexión a internet o GitHub no accesible en este momento.',
      );
    }

    if (response.statusCode == 404) {
      throw Exception(
        'Aún no hay ninguna versión publicada en GitHub Releases.',
      );
    }
    if (response.statusCode == 403 || response.statusCode == 429) {
      throw Exception(
        'Límite temporal de consultas de GitHub alcanzado. Inténtalo en unos minutos.',
      );
    }
    if (response.statusCode != 200) {
      throw Exception(
        'No se pudo consultar el repositorio de actualizaciones (HTTP ${response.statusCode}).',
      );
    }

    final data = json.decode(response.body) as Map<String, dynamic>;
    final tagName = (data['tag_name'] as String? ?? '').trim();
    final releaseNotes = (data['body'] as String? ?? '').trim().isNotEmpty
        ? (data['body'] as String).trim()
        : 'Sin notas de versión.';
    final assets = data['assets'] as List<dynamic>? ?? const [];

    final apkDownloadUrl = _selectApkAssetUrl(assets);

    final hasUpdate = isNewerVersion(
          tagName,
          currentVersion,
          currentBuildNumber: currentBuild,
        ) &&
        apkDownloadUrl != null;

    return UpdateInfo(
      hasUpdate: hasUpdate,
      currentVersion: fullCurrent,
      latestVersion: tagName.replaceAll(RegExp(r'^[vV]'), ''),
      downloadUrl: apkDownloadUrl,
      releaseNotes: releaseNotes,
    );
  }

  /// Selecciona el asset APK más adecuado (prioriza SecureDeck-*.apk y app-release.apk por HTTPS).
  static String? _selectApkAssetUrl(List<dynamic> assets) {
    String? namedSecureDeckApk;
    String? defaultReleaseApk;
    String? anyApk;

    for (final asset in assets) {
      if (asset is! Map<String, dynamic>) continue;
      final name = (asset['name'] as String? ?? '').trim();
      final lowerName = name.toLowerCase();
      final url = (asset['browser_download_url'] as String? ?? '').trim();
      if (!lowerName.endsWith('.apk') || !url.startsWith('https://')) {
        continue;
      }
      if (lowerName.startsWith('securedeck')) {
        namedSecureDeckApk ??= url;
      } else if (lowerName == 'app-release.apk') {
        defaultReleaseApk ??= url;
      } else {
        anyApk ??= url;
      }
    }

    return namedSecureDeckApk ?? defaultReleaseApk ?? anyApk;
  }

  /// Reintenta lanzar el instalador nativo sobre el último APK descargado en caché.
  Future<OtaEvent> retryInstallLastDownloadedApk() async {
    final path = _lastDownloadedApkPath;
    if (path == null || path.isEmpty) {
      return const OtaEvent(
        OtaStatus.INTERNAL_ERROR,
        'No hay ningún APK descargado en caché. Vuelve a descargar la actualización.',
      );
    }
    final file = File(path);
    if (!await file.exists()) {
      return const OtaEvent(
        OtaStatus.INTERNAL_ERROR,
        'El archivo de actualización ya no existe en caché. Vuelve a descargarlo.',
      );
    }
    return _invokeNativeInstaller(path);
  }

  Future<OtaEvent> _invokeNativeInstaller(String apkPath) async {
    try {
      final installResult = await _platformAdapter.installApk(apkPath);
      if (installResult == 'PERMISSION_REQUIRED') {
        return const OtaEvent(
          OtaStatus.PERMISSION_NOT_GRANTED_ERROR,
          'Activa "Instalar aplicaciones desconocidas" para SecureDeck en Ajustes de Android y pulsa Reintentar instalación.',
        );
      }
      if (installResult == 'INSTALL_STARTED') {
        return const OtaEvent(
          OtaStatus.INSTALLING,
          'Instalador de Android abierto exitosamente.',
        );
      }
      return OtaEvent(
        OtaStatus.INTERNAL_ERROR,
        installResult ?? 'Error al iniciar la instalación nativa.',
      );
    } catch (channelError) {
      return OtaEvent(
        OtaStatus.INTERNAL_ERROR,
        'Error en el instalador nativo: $channelError',
      );
    }
  }

  /// Descarga el APK en streaming al directorio temporal/caché y lanza el instalador nativo seguro.
  Stream<OtaEvent> startOtaUpdate(String downloadUrl) async* {
    if (_isUpdating) {
      yield const OtaEvent(
        OtaStatus.ALREADY_RUNNING_ERROR,
        'Ya existe una descarga o actualización en curso.',
      );
      return;
    }

    final cleanUrl = downloadUrl.trim();
    final uri = Uri.tryParse(cleanUrl);
    if (uri == null ||
        !uri.isScheme('https') ||
        !cleanUrl.toLowerCase().endsWith('.apk')) {
      yield const OtaEvent(
        OtaStatus.INTERNAL_ERROR,
        'URL de descarga no válida (se requiere HTTPS terminado en .apk).',
      );
      return;
    }

    _isUpdating = true;
    IOSink? sink;
    File? apkFile;

    try {
      yield const OtaEvent(OtaStatus.DOWNLOADING, '0');

      final request = http.Request('GET', uri)
        ..followRedirects = true
        ..maxRedirects = 5;
      request.headers['User-Agent'] = 'SecureDeck-App';
      request.headers['Accept'] = 'application/octet-stream';

      final response =
          await _httpClient.send(request).timeout(const Duration(seconds: 30));

      if (response.statusCode != 200) {
        yield OtaEvent(
          OtaStatus.INTERNAL_ERROR,
          'Fallo al descargar el archivo de actualización (HTTP ${response.statusCode}).',
        );
        return;
      }

      final contentLength = response.contentLength ?? 0;
      final cacheDir = await _platformAdapter.getDownloadDirectory();
      if (!await cacheDir.exists()) {
        await cacheDir.create(recursive: true);
      }
      apkFile = File(
          '${cacheDir.path}${Platform.pathSeparator}securedeck_update.apk');

      if (await apkFile.exists()) {
        try {
          await apkFile.delete();
        } catch (_) {}
      }

      sink = apkFile.openWrite();
      var receivedBytes = 0;
      var lastReportedPercent = -1;
      final headerBytes = <int>[];

      await for (final chunk in response.stream) {
        if (headerBytes.length < 4 && chunk.isNotEmpty) {
          final needed = 4 - headerBytes.length;
          headerBytes.addAll(chunk.take(needed));
        }
        sink.add(chunk);
        receivedBytes += chunk.length;
        if (contentLength > 0) {
          final percent =
              ((receivedBytes / contentLength) * 100).clamp(0, 100).toInt();
          if (percent > lastReportedPercent) {
            lastReportedPercent = percent;
            yield OtaEvent(OtaStatus.DOWNLOADING, percent.toString());
          }
        }
      }

      await sink.flush();
      await sink.close();
      sink = null;

      // Validar que la descarga no esté vacía y tenga cabecera PKZIP válida de APK (PK\x03\x04)
      final isValidApkZip = receivedBytes > 4 &&
          headerBytes.length == 4 &&
          headerBytes[0] == 0x50 &&
          headerBytes[1] == 0x4B &&
          headerBytes[2] == 0x03 &&
          headerBytes[3] == 0x04;
      if (!isValidApkZip) {
        try {
          await apkFile.delete();
        } catch (_) {}
        yield const OtaEvent(
          OtaStatus.INTERNAL_ERROR,
          'El archivo descargado no es un paquete APK válido o quedó incompleto.',
        );
        return;
      }

      _lastDownloadedApkPath = apkFile.path;
      yield const OtaEvent(OtaStatus.INSTALLING, '100');

      yield await _invokeNativeInstaller(apkFile.path);
    } on TimeoutException {
      yield const OtaEvent(
        OtaStatus.INTERNAL_ERROR,
        'Tiempo de espera agotado al descargar la actualización. Comprueba tu conexión.',
      );
    } on SocketException {
      yield const OtaEvent(
        OtaStatus.INTERNAL_ERROR,
        'Se perdió la conexión de red durante la descarga del APK.',
      );
    } catch (e) {
      yield OtaEvent(OtaStatus.INTERNAL_ERROR, e.toString());
    } finally {
      if (sink != null) {
        try {
          await sink.close();
        } catch (_) {}
      }
      _isUpdating = false;
    }
  }

  /// Extrae el número de build inferido de un tag de Release (`v1.0.45` → `45`, `v1.0.0+12` → `12`).
  static int? extractBuildNumberFromTag(String tag) {
    final cleaned = tag.replaceAll(RegExp(r'^[vV]'), '').trim();
    if (cleaned.isEmpty) return null;
    final plusParts = cleaned.split('+');
    if (plusParts.length > 1) {
      final explicit = int.tryParse(plusParts[1].trim());
      if (explicit != null && explicit > 0) return explicit;
    }
    final semverCore = plusParts[0].split('-').first;
    final nums = semverCore
        .split('.')
        .map((segment) => int.tryParse(segment.trim()))
        .toList();
    if (nums.length >= 3 && nums[2] != null && nums[2]! > 0) {
      return nums[2];
    }
    return null;
  }

  /// Compara numéricamente si `latestTag` es estrictamente superior a la app instalada
  /// (`currentVersion` + `currentBuildNumber`), contemplando el esquema CI `v1.0.X` → build `X`.
  static bool isNewerVersion(
    String latestTag,
    String currentVersion, {
    String? currentBuildNumber,
  }) {
    final cleanLatest = latestTag.replaceAll(RegExp(r'^[vV]'), '').trim();
    final cleanCurrent = currentVersion.replaceAll(RegExp(r'^[vV]'), '').trim();

    if (cleanLatest.isEmpty || cleanCurrent.isEmpty) return false;

    final latestParts = cleanLatest.split('+');
    final currentParts = cleanCurrent.split('+');

    final latestSemver = latestParts[0]
        .split('-')
        .first
        .split('.')
        .map((e) => int.tryParse(e.trim()) ?? 0)
        .toList();
    final currentSemver = currentParts[0]
        .split('-')
        .first
        .split('.')
        .map((e) => int.tryParse(e.trim()) ?? 0)
        .toList();

    while (latestSemver.length < 3) {
      latestSemver.add(0);
    }
    while (currentSemver.length < 3) {
      currentSemver.add(0);
    }

    for (var i = 0; i < 3; i++) {
      if (latestSemver[i] > currentSemver[i]) return true;
      if (latestSemver[i] < currentSemver[i]) return false;
    }

    // SemVer idéntico (ej. 1.0.45 == 1.0.45): comparar build number explícito o inferido de v1.0.X
    final explicitLatestBuild =
        latestParts.length > 1 ? (int.tryParse(latestParts[1].trim()) ?? 0) : 0;
    final latestBuild = explicitLatestBuild > 0
        ? explicitLatestBuild
        : (extractBuildNumberFromTag(cleanLatest) ?? 0);

    final embeddedCurrentBuild = currentParts.length > 1
        ? (int.tryParse(currentParts[1].trim()) ?? 0)
        : 0;
    final paramCurrentBuild =
        (currentBuildNumber != null && currentBuildNumber.trim().isNotEmpty)
            ? (int.tryParse(currentBuildNumber.trim()) ?? 0)
            : 0;
    final currentBuild =
        paramCurrentBuild > 0 ? paramCurrentBuild : embeddedCurrentBuild;

    if (latestBuild > 0 && currentBuild > 0) {
      return latestBuild > currentBuild;
    }

    return false;
  }
}
