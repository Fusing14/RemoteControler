/// Servicio de actualización automática dentro de la app (In-App OTA Updater Zero-Trust).
/// - Whitelist estricta de dominios HTTPS (api.github.com, github.com, objects.githubusercontent.com)
///   con validación por salto en redirecciones HTTP.
/// - Verificación obligatoria de integridad SHA-256 en disco en tiempo constante antes de instalar.
/// - Protección anti-downgrade estricta basada en buildNumber.
/// - Limpieza automática de caché de APKs obsoletos/parciales y despacho controlado a FileProvider.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:cryptography/cryptography.dart';
import 'package:http/http.dart' as http;

import '../transport/certificate_pinning.dart';

/// Estados posibles durante el proceso de actualización OTA.
enum OtaStatus {
  DOWNLOADING,
  VERIFYING,
  INSTALLING,
  ALREADY_RUNNING_ERROR,
  PERMISSION_NOT_GRANTED_ERROR,
  INTERNAL_ERROR,
}

/// Excepción específica para bloqueos de seguridad en el canal OTA.
class OtaSecurityException implements Exception {
  final String message;
  const OtaSecurityException(this.message);

  @override
  String toString() => message;
}

/// Evento emitido durante la descarga, verificación e instalación del APK.
class OtaEvent {
  final OtaStatus status;
  final String? value;

  const OtaEvent(this.status, [this.value]);
}

class UpdateInfo {
  final bool hasUpdate;
  final String currentVersion;
  final String latestVersion;
  final int? remoteBuildNumber;
  final String? downloadUrl;
  final String? sha256Url;
  final String? releaseNotes;

  const UpdateInfo({
    required this.hasUpdate,
    required this.currentVersion,
    required this.latestVersion,
    this.remoteBuildNumber,
    this.downloadUrl,
    this.sha256Url,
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

  /// Dominios HTTPS estrictamente autorizados para API y assets OTA iniciales.
  static const Set<String> allowedOtaHosts = {
    'api.github.com',
    'github.com',
    'objects.githubusercontent.com',
  };

  /// Dominios HTTPS autorizados en saltos de redirección 3xx de GitHub Releases.
  static const Set<String> allowedRedirectHosts = {
    'api.github.com',
    'github.com',
    'objects.githubusercontent.com',
    'release-assets.githubusercontent.com',
  };

  static const int _maxRedirects = 5;
  static const int _maxSha256ResponseBytes = 8192;
  static final RegExp _sha256HexPattern = RegExp(r'^[0-9a-f]{64}$');
  static final RegExp _sha256LinePattern =
      RegExp(r'^([a-fA-F0-9]{64})(?:[ \t]+\*?(.+))?$');

  final http.Client _httpClient;
  final String _releasesUrl;
  final UpdaterPlatformAdapter _platformAdapter;
  bool _isUpdating = false;
  String? _lastDownloadedApkPath;
  String? _lastVerifiedSha256;
  int? _lastVerifiedRemoteBuildNumber;

  UpdaterService({
    http.Client? httpClient,
    String? releasesUrl,
    UpdaterPlatformAdapter? platformAdapter,
  })  : _httpClient = httpClient ?? http.Client(),
        _releasesUrl = releasesUrl ?? _defaultReleasesUrl,
        _platformAdapter =
            platformAdapter ?? const DefaultUpdaterPlatformAdapter();

  /// Ruta del último APK descargado y verificado en caché (para reintentar tras permisos).
  String? get lastDownloadedApkPath => _lastDownloadedApkPath;

  /// Hash SHA-256 verificado del último APK descargado.
  String? get lastVerifiedSha256 => _lastVerifiedSha256;

  /// Valida que un [Uri] pertenezca estrictamente a la lista blanca HTTPS de GitHub.
  static bool isTrustedOtaUri(Uri uri, {bool allowRedirectCdn = false}) {
    if (!uri.isScheme('https')) return false;
    if (uri.userInfo.isNotEmpty) return false;
    if (uri.hasPort && uri.port != 443) return false;
    final host = uri.host.trim().toLowerCase();
    if (host.isEmpty) return false;
    final whitelist =
        allowRedirectCdn ? allowedRedirectHosts : allowedOtaHosts;
    return whitelist.contains(host);
  }

  /// Valida una URL en texto contra la lista blanca HTTPS estricta de OTA.
  static bool isTrustedOtaUrl(
    String? rawUrl, {
    bool allowRedirectCdn = false,
  }) {
    if (rawUrl == null) return false;
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return false;
    final uri = Uri.tryParse(trimmed);
    if (uri == null) return false;
    return isTrustedOtaUri(uri, allowRedirectCdn: allowRedirectCdn);
  }

  /// Compara dos hashes SHA-256 hexadecimales (64 chars) en tiempo constante.
  static bool verifySha256ConstantTime(String actualHex, String expectedHex) {
    final normActual = actualHex.trim().toLowerCase();
    final normExpected = expectedHex.trim().toLowerCase();
    if (!_sha256HexPattern.hasMatch(normActual) ||
        !_sha256HexPattern.hasMatch(normExpected)) {
      return false;
    }
    return CertificatePinningVerifier.constantTimeEquals(
      normActual,
      normExpected,
    );
  }

  /// Calcula el SHA-256 en streaming de un archivo en disco (64 chars hex en minúsculas).
  static Future<String> computeFileSha256(File file) async {
    final sink = Sha256().newHashSink();
    await for (final chunk in file.openRead()) {
      sink.add(chunk);
    }
    sink.close();
    final hash = await sink.hash();
    final sb = StringBuffer();
    for (final b in hash.bytes) {
      sb.write(b.toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }

  /// Parsea un archivo `.sha256` en formato estándar `<hash>  <filename>` (o `<hash>`).
  /// Si [expectedApkFilename] se indica y el archivo especifica nombre, exige coincidencia.
  static String? parseSha256Checksum(
    String rawContent, {
    String? expectedApkFilename,
  }) {
    final normalizedExpected = expectedApkFilename?.trim().toLowerCase();
    final lines = const LineSplitter()
        .convert(rawContent)
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList();

    if (lines.isEmpty) return null;

    String? unnamedCandidate;
    for (final line in lines) {
      final match = _sha256LinePattern.firstMatch(line);
      if (match == null) continue;
      final hash = match.group(1)!.toLowerCase();
      final rawName = match.group(2)?.trim();
      if (rawName == null || rawName.isEmpty) {
        unnamedCandidate ??= hash;
        continue;
      }
      final basename = rawName.split(RegExp(r'[/\\]')).last.toLowerCase();
      if (normalizedExpected == null || basename == normalizedExpected) {
        return hash;
      }
    }

    // Solo aceptar hash sin nombre si no hubo conflicto con archivos nombrados.
    return unnamedCandidate;
  }

  /// Elimina APKs obsoletos y archivos parciales en el directorio de caché OTA.
  Future<int> cleanupStaleApkCache({String? preservePath}) async {
    var deletedCount = 0;
    try {
      final cacheDir = await _platformAdapter.getDownloadDirectory();
      if (!await cacheDir.exists()) return 0;

      String? normalizedPreserve;
      if (preservePath != null && preservePath.trim().isNotEmpty) {
        normalizedPreserve = File(preservePath).absolute.path.toLowerCase();
      }

      await for (final entity in cacheDir.list(followLinks: false)) {
        if (entity is! File) continue;
        final segments = entity.uri.pathSegments;
        final lowerName =
            segments.isNotEmpty ? segments.last.toLowerCase() : '';
        final isOtaArtifact = lowerName.endsWith('.apk') ||
            lowerName.endsWith('.apk.part') ||
            lowerName.endsWith('.apk.tmp');
        if (!isOtaArtifact) continue;
        if (normalizedPreserve != null &&
            entity.absolute.path.toLowerCase() == normalizedPreserve) {
          continue;
        }
        try {
          await entity.delete();
          deletedCount++;
        } catch (_) {}
      }
    } catch (_) {
      // La limpieza de caché nunca debe bloquear el arranque ni la app.
    }
    return deletedCount;
  }

  /// Abre los ajustes de Android para permitir "Instalar aplicaciones desconocidas".
  Future<void> openInstallPermissionSettings() async {
    await _platformAdapter.openInstallPermissionSettings();
  }

  /// Muestra una notificación nativa en el sistema informando de la actualización disponible.
  Future<void> showUpdateNotification(UpdateInfo info) async {
    if (!info.hasUpdate) return;
    await _platformAdapter.showUpdateNotification(info);
  }

  /// Ejecuta un GET HTTP validando estrictamente tanto el origen inicial como
  /// cada redirección 3xx contra la whitelist HTTPS de GitHub.
  Future<http.StreamedResponse> _sendValidatedGet(
    Uri initialUri, {
    required Map<String, String> headers,
    required Duration timeout,
  }) async {
    if (!isTrustedOtaUri(initialUri, allowRedirectCdn: false)) {
      throw OtaSecurityException(
        'URL bloqueada por política Zero-Trust (solo HTTPS en api.github.com, github.com u objects.githubusercontent.com): ${initialUri.host}',
      );
    }

    var currentUri = initialUri;
    for (var redirectCount = 0;
        redirectCount <= _maxRedirects;
        redirectCount++) {
      final request = http.Request('GET', currentUri)
        ..followRedirects = false
        ..headers.addAll(headers);

      final response = await _httpClient.send(request).timeout(timeout);
      final isRedirect = response.statusCode == 301 ||
          response.statusCode == 302 ||
          response.statusCode == 303 ||
          response.statusCode == 307 ||
          response.statusCode == 308;

      if (!isRedirect) {
        return response;
      }

      final location = response.headers['location']?.trim();
      try {
        await response.stream.drain<void>();
      } catch (_) {}

      if (location == null || location.isEmpty) {
        throw const OtaSecurityException(
          'Redirección HTTP inválida sin cabecera Location.',
        );
      }

      final nextUri = currentUri.resolve(location);
      if (!isTrustedOtaUri(nextUri, allowRedirectCdn: true)) {
        throw OtaSecurityException(
          'Redirección bloqueada por política Zero-Trust hacia destino no autorizado (${nextUri.scheme}://${nextUri.host}).',
        );
      }
      currentUri = nextUri;
    }

    throw const OtaSecurityException(
      'Demasiadas redirecciones al descargar la actualización.',
    );
  }

  /// Consulta la versión instalada y la compara numéricamente con la última Release de GitHub.
  Future<UpdateInfo> checkForUpdate() async {
    final releasesUri = Uri.tryParse(_releasesUrl.trim());
    if (releasesUri == null || !isTrustedOtaUri(releasesUri)) {
      throw const OtaSecurityException(
        'URL de API de actualizaciones rechazada: debe usar HTTPS en api.github.com, github.com u objects.githubusercontent.com.',
      );
    }

    final packageInfo = await _platformAdapter.getInstalledVersion();
    final currentVersion = packageInfo.version.trim();
    final currentBuild = packageInfo.buildNumber.trim();
    final installedBuildNum = int.tryParse(currentBuild) ?? 0;
    final fullCurrent = currentBuild.isNotEmpty
        ? '$currentVersion+$currentBuild'
        : currentVersion;

    http.StreamedResponse streamedResponse;
    try {
      streamedResponse = await _sendValidatedGet(
        releasesUri,
        headers: const {
          'Accept': 'application/vnd.github+json',
          'User-Agent': 'SecureDeck-App',
        },
        timeout: const Duration(seconds: 12),
      );
    } on TimeoutException {
      throw Exception(
        'Tiempo de espera agotado al conectar con GitHub Releases. Revisa tu conexión.',
      );
    } on SocketException {
      throw Exception(
        'Sin conexión a internet o GitHub no accesible en este momento.',
      );
    }

    final response = await http.Response.fromStream(streamedResponse);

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

    final selectedApk = _selectApkAsset(assets);
    final apkDownloadUrl = selectedApk?.url;
    final sha256Url = selectedApk != null
        ? _selectSha256AssetUrl(assets, selectedApk.name)
        : null;

    final remoteBuildNumber = extractBuildNumberFromTag(tagName) ??
        (apkDownloadUrl != null
            ? extractBuildNumberFromUrl(apkDownloadUrl)
            : null);

    // Anti-downgrade estricto: si conocemos build remoto e instalado, remoteBuild debe ser > installedBuild
    final passesAntiDowngrade = installedBuildNum <= 0 ||
        (remoteBuildNumber != null && remoteBuildNumber > installedBuildNum);

    final hasUpdate = isNewerVersion(
          tagName,
          currentVersion,
          currentBuildNumber: currentBuild,
        ) &&
        passesAntiDowngrade &&
        apkDownloadUrl != null;

    return UpdateInfo(
      hasUpdate: hasUpdate,
      currentVersion: fullCurrent,
      latestVersion: tagName.replaceAll(RegExp(r'^[vV]'), ''),
      remoteBuildNumber: remoteBuildNumber,
      downloadUrl: apkDownloadUrl,
      sha256Url: sha256Url,
      releaseNotes: releaseNotes,
    );
  }

  /// Selecciona el asset APK más adecuado perteneciente a la whitelist HTTPS.
  static ({String name, String url})? _selectApkAsset(List<dynamic> assets) {
    ({String name, String url})? namedSecureDeckApk;
    ({String name, String url})? defaultReleaseApk;
    ({String name, String url})? anyApk;

    for (final asset in assets) {
      if (asset is! Map<String, dynamic>) continue;
      final name = (asset['name'] as String? ?? '').trim();
      final lowerName = name.toLowerCase();
      final url = (asset['browser_download_url'] as String? ?? '').trim();
      if (!lowerName.endsWith('.apk') || !isTrustedOtaUrl(url)) {
        continue;
      }
      if (lowerName.startsWith('securedeck')) {
        namedSecureDeckApk ??= (name: name, url: url);
      } else if (lowerName == 'app-release.apk') {
        defaultReleaseApk ??= (name: name, url: url);
      } else {
        anyApk ??= (name: name, url: url);
      }
    }

    return namedSecureDeckApk ?? defaultReleaseApk ?? anyApk;
  }

  /// Selecciona el asset `.sha256` correspondiente al APK, validado contra la whitelist HTTPS.
  static String? _selectSha256AssetUrl(
    List<dynamic> assets,
    String apkAssetName,
  ) {
    final exactTarget = '${apkAssetName.trim().toLowerCase()}.sha256';
    String? exactMatch;
    String? fallbackApkSha256;

    for (final asset in assets) {
      if (asset is! Map<String, dynamic>) continue;
      final name = (asset['name'] as String? ?? '').trim();
      final lowerName = name.toLowerCase();
      final url = (asset['browser_download_url'] as String? ?? '').trim();
      if (!lowerName.endsWith('.sha256') || !isTrustedOtaUrl(url)) {
        continue;
      }
      if (lowerName == exactTarget) {
        exactMatch ??= url;
      } else if (lowerName.endsWith('.apk.sha256')) {
        fallbackApkSha256 ??= url;
      }
    }

    return exactMatch ?? fallbackApkSha256;
  }

  /// Reintenta lanzar el instalador nativo sobre el último APK verificado en caché,
  /// revalidando su SHA-256 en disco y la política anti-downgrade antes de invocar FileProvider.
  Future<OtaEvent> retryInstallLastDownloadedApk() async {
    final path = _lastDownloadedApkPath;
    final expectedSha256 = _lastVerifiedSha256;
    if (path == null ||
        path.isEmpty ||
        expectedSha256 == null ||
        expectedSha256.isEmpty) {
      return const OtaEvent(
        OtaStatus.INTERNAL_ERROR,
        'No hay ningún APK verificado en caché. Vuelve a descargar la actualización.',
      );
    }

    final installed = await _platformAdapter.getInstalledVersion();
    final installedBuild = int.tryParse(installed.buildNumber.trim()) ?? 0;
    final cachedBuild = _lastVerifiedRemoteBuildNumber;
    if (installedBuild > 0 &&
        (cachedBuild == null || cachedBuild <= installedBuild)) {
      return OtaEvent(
        OtaStatus.INTERNAL_ERROR,
        'Instalación bloqueada por protección anti-downgrade (build ${cachedBuild ?? "desconocido"} <= instalado $installedBuild).',
      );
    }

    final file = File(path);
    if (!await file.exists()) {
      _clearCachedApkState();
      return const OtaEvent(
        OtaStatus.INTERNAL_ERROR,
        'El archivo de actualización ya no existe en caché. Vuelve a descargarlo.',
      );
    }

    final actualSha256 = await computeFileSha256(file);
    if (!verifySha256ConstantTime(actualSha256, expectedSha256)) {
      await _safeDelete(file);
      _clearCachedApkState();
      return const OtaEvent(
        OtaStatus.INTERNAL_ERROR,
        'Error de integridad SHA-256 al revalidar el APK en caché. Archivo eliminado por seguridad.',
      );
    }

    return _invokeNativeInstaller(path);
  }

  void _clearCachedApkState() {
    _lastDownloadedApkPath = null;
    _lastVerifiedSha256 = null;
    _lastVerifiedRemoteBuildNumber = null;
  }

  Future<void> _safeDelete(File? file) async {
    if (file == null) return;
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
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

  /// Descarga y valida el checksum SHA-256 oficial de la Release antes de instalar el APK.
  Future<String> _fetchExpectedSha256(
    Uri sha256Uri, {
    required String expectedApkFilename,
  }) async {
    final response = await _sendValidatedGet(
      sha256Uri,
      headers: const {
        'User-Agent': 'SecureDeck-App',
        'Accept': 'text/plain, application/octet-stream',
      },
      timeout: const Duration(seconds: 15),
    );

    if (response.statusCode != 200) {
      try {
        await response.stream.drain<void>();
      } catch (_) {}
      throw OtaSecurityException(
        'No se encontró el archivo de verificación SHA-256 de la release (HTTP ${response.statusCode}). Instalación bloqueada por seguridad.',
      );
    }

    final bytes = <int>[];
    await for (final chunk in response.stream) {
      bytes.addAll(chunk);
      if (bytes.length > _maxSha256ResponseBytes) {
        throw const OtaSecurityException(
          'El archivo de verificación SHA-256 supera el tamaño máximo permitido.',
        );
      }
    }

    final body = utf8.decode(bytes, allowMalformed: false);
    final parsed = parseSha256Checksum(
      body,
      expectedApkFilename: expectedApkFilename,
    );
    if (parsed == null) {
      throw const OtaSecurityException(
        'El archivo .sha256 de la release tiene un formato inválido o no corresponde al APK solicitado.',
      );
    }
    return parsed;
  }

  /// Descarga el APK y su `.sha256` desde dominios HTTPS autorizados, aplica
  /// anti-downgrade estricto, verifica SHA-256 en disco en tiempo constante y
  /// lanza el instalador nativo seguro.
  Stream<OtaEvent> startOtaUpdate(
    String downloadUrl, {
    String? sha256Url,
    int? remoteBuildNumber,
    String? remoteVersion,
  }) async* {
    if (_isUpdating) {
      yield const OtaEvent(
        OtaStatus.ALREADY_RUNNING_ERROR,
        'Ya existe una descarga o actualización en curso.',
      );
      return;
    }

    final cleanUrl = downloadUrl.trim();
    final apkUri = Uri.tryParse(cleanUrl);
    if (apkUri == null ||
        !isTrustedOtaUri(apkUri) ||
        !apkUri.path.toLowerCase().endsWith('.apk')) {
      yield const OtaEvent(
        OtaStatus.INTERNAL_ERROR,
        'URL de descarga rechazada por política Zero-Trust (solo se permiten URLs HTTPS oficiales de GitHub terminadas en .apk).',
      );
      return;
    }

    final sha256Uri = (sha256Url != null && sha256Url.trim().isNotEmpty)
        ? Uri.tryParse(sha256Url.trim())
        : Uri(
            scheme: apkUri.scheme,
            host: apkUri.host,
            port: apkUri.hasPort ? apkUri.port : null,
            path: '${apkUri.path}.sha256',
          );
    if (sha256Uri == null ||
        !isTrustedOtaUri(sha256Uri) ||
        !sha256Uri.path.toLowerCase().endsWith('.sha256')) {
      yield const OtaEvent(
        OtaStatus.INTERNAL_ERROR,
        'URL del archivo SHA-256 rechazada por política Zero-Trust.',
      );
      return;
    }

    // Anti-downgrade estricto ANTES de realizar cualquier petición de red
    final installed = await _platformAdapter.getInstalledVersion();
    final installedBuild = int.tryParse(installed.buildNumber.trim()) ?? 0;
    final effectiveRemoteBuild = remoteBuildNumber ??
        (remoteVersion != null
            ? extractBuildNumberFromTag(remoteVersion)
            : null) ??
        extractBuildNumberFromUrl(cleanUrl);

    if (installedBuild > 0 &&
        (effectiveRemoteBuild == null ||
            effectiveRemoteBuild <= installedBuild)) {
      yield OtaEvent(
        OtaStatus.INTERNAL_ERROR,
        'Actualización bloqueada por protección anti-downgrade (build remoto ${effectiveRemoteBuild ?? "desconocido"} <= instalado $installedBuild).',
      );
      return;
    }

    _isUpdating = true;
    IOSink? sink;
    File? partFile;
    File? finalApkFile;

    try {
      // 1. Limpiar APKs obsoletos/parciales antes de iniciar la descarga
      _clearCachedApkState();
      await cleanupStaleApkCache();

      yield const OtaEvent(OtaStatus.DOWNLOADING, '0');

      // 2. Descargar y validar el archivo .sha256 oficial de la Release
      final apkBasename = apkUri.pathSegments.isNotEmpty
          ? apkUri.pathSegments.last
          : 'securedeck_update.apk';
      final expectedSha256 = await _fetchExpectedSha256(
        sha256Uri,
        expectedApkFilename: apkBasename,
      );

      // 3. Descargar el APK en streaming validando cada redirección HTTPS
      final response = await _sendValidatedGet(
        apkUri,
        headers: const {
          'User-Agent': 'SecureDeck-App',
          'Accept': 'application/octet-stream',
        },
        timeout: const Duration(seconds: 30),
      );

      if (response.statusCode != 200) {
        try {
          await response.stream.drain<void>();
        } catch (_) {}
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

      partFile = File(
        '${cacheDir.path}${Platform.pathSeparator}securedeck_update.apk.part',
      );
      finalApkFile = File(
        '${cacheDir.path}${Platform.pathSeparator}securedeck_update.apk',
      );

      await _safeDelete(partFile);
      await _safeDelete(finalApkFile);

      sink = partFile.openWrite();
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

      // 4. Validar integridad estructural (no truncado + cabecera PKZIP PK\x03\x04)
      final isTruncated = contentLength > 0 && receivedBytes != contentLength;
      final isValidApkZip = receivedBytes > 4 &&
          headerBytes.length == 4 &&
          headerBytes[0] == 0x50 &&
          headerBytes[1] == 0x4B &&
          headerBytes[2] == 0x03 &&
          headerBytes[3] == 0x04;
      if (isTruncated || !isValidApkZip) {
        await _safeDelete(partFile);
        yield const OtaEvent(
          OtaStatus.INTERNAL_ERROR,
          'El archivo descargado no es un paquete APK válido o quedó incompleto.',
        );
        return;
      }

      // 5. Verificación criptográfica SHA-256 obligatoria sobre el archivo en disco
      yield const OtaEvent(
        OtaStatus.VERIFYING,
        'Verificando integridad SHA-256...',
      );

      final actualSha256 = await computeFileSha256(partFile);
      if (!verifySha256ConstantTime(actualSha256, expectedSha256)) {
        await _safeDelete(partFile);
        _clearCachedApkState();
        yield const OtaEvent(
          OtaStatus.INTERNAL_ERROR,
          'Verificación SHA-256 fallida: el APK descargado está corrupto o no coincide con la firma oficial. Archivo eliminado.',
        );
        return;
      }

      // 6. Promover el APK verificado y lanzar el instalador nativo
      final verifiedFile = await partFile.rename(finalApkFile.path);
      partFile = null;
      _lastDownloadedApkPath = verifiedFile.path;
      _lastVerifiedSha256 = expectedSha256;
      _lastVerifiedRemoteBuildNumber = effectiveRemoteBuild;

      yield await _invokeNativeInstaller(verifiedFile.path);
    } on OtaSecurityException catch (secError) {
      await _safeDelete(partFile);
      yield OtaEvent(OtaStatus.INTERNAL_ERROR, secError.message);
    } on TimeoutException {
      await _safeDelete(partFile);
      yield const OtaEvent(
        OtaStatus.INTERNAL_ERROR,
        'Tiempo de espera agotado al descargar la actualización. Comprueba tu conexión.',
      );
    } on SocketException {
      await _safeDelete(partFile);
      yield const OtaEvent(
        OtaStatus.INTERNAL_ERROR,
        'Se perdió la conexión de red durante la descarga del APK.',
      );
    } catch (e) {
      await _safeDelete(partFile);
      yield OtaEvent(OtaStatus.INTERNAL_ERROR, e.toString());
    } finally {
      if (sink != null) {
        try {
          await sink.close();
        } catch (_) {}
      }
      await _safeDelete(partFile);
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

  /// Extrae el número de build desde una URL o nombre de asset (`SecureDeck-v1.0.45.apk` → `45`).
  static int? extractBuildNumberFromUrl(String rawUrl) {
    final uri = Uri.tryParse(rawUrl.trim());
    final path = uri?.path ?? rawUrl;
    final match = RegExp(
      r'(?:^|[/_\-])v?(\d+\.\d+\.\d+(?:\+\d+)?)',
      caseSensitive: false,
    ).allMatches(path);
    int? extracted;
    for (final m in match) {
      final candidate = extractBuildNumberFromTag(m.group(1)!);
      if (candidate != null && candidate > 0) {
        extracted = candidate;
      }
    }
    return extracted;
  }

  /// Compara numéricamente si `latestTag` es estrictamente superior a la app instalada
  /// (`currentVersion` + `currentBuildNumber`), aplicando anti-downgrade estricto por build.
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

    // Protección anti-downgrade estricta: nunca permitir un build remoto <= instalado
    if (latestBuild > 0 && currentBuild > 0 && latestBuild <= currentBuild) {
      return false;
    }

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

    if (latestBuild > 0 && currentBuild > 0) {
      return latestBuild > currentBuild;
    }

    return false;
  }
}
