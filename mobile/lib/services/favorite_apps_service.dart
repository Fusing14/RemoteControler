/// Servicio de persistencia local para "Mis Aplicaciones • Acceso Rápido".
/// Soporta tanto aplicaciones del PC (Win32 .lnk/.exe/.appref-ms y UWP/Store shell:AppsFolder\...)
/// como páginas web (http/https), persistidas por cada ordenador vinculado (`hostId`).
library;

import 'dart:convert';

import '../crypto/key_manager.dart';

/// Tipo de acceso directo fijado en el panel de Acceso Rápido.
enum FavoriteItemType {
  app,
  web,
}

/// Modelo inmutable de una aplicación o página web fijada en Acceso Rápido.
class FavoriteApp {
  final String type; // 'app' o 'web'
  final String appId;
  final String name;
  final String targetPath;
  final String url;
  final String platform;

  const FavoriteApp({
    this.type = 'app',
    this.appId = '',
    required this.name,
    this.targetPath = '',
    this.url = '',
    this.platform = 'SYSTEM',
  });

  bool get isWeb => type.toLowerCase() == 'web';
  bool get isApp => !isWeb;

  /// Clave normalizada para deduplicación y búsqueda segura.
  String get uniqueKey {
    if (isWeb && url.trim().isNotEmpty) {
      return 'web:${url.trim().toLowerCase()}';
    }
    if (appId.trim().isNotEmpty) {
      return 'id:${appId.trim().toLowerCase()}';
    }
    if (targetPath.trim().isNotEmpty) {
      return 'path:${targetPath.trim().toLowerCase()}';
    }
    return 'name:${name.trim().toLowerCase()}';
  }

  /// Nombre del comando Zero-Trust en el Host (`OPEN_URL` para webs, `APP_LAUNCH` para apps).
  String get commandId => isWeb ? 'OPEN_URL' : 'APP_LAUNCH';

  /// Construye el payload validado compatible con `AppLaunchPayload` o `OpenUrlPayload` del Host.
  Map<String, dynamic> toLaunchPayload() {
    if (isWeb) {
      return {'url': url.trim()};
    }
    final payload = <String, dynamic>{
      'platform': platform.toUpperCase(),
    };
    if (appId.trim().isNotEmpty) {
      payload['app_id'] = appId.trim();
    }
    if (targetPath.trim().isNotEmpty) {
      payload['target_path'] = targetPath.trim();
    }
    return payload;
  }

  Map<String, dynamic> toJson() => {
        'type': isWeb ? 'web' : 'app',
        'app_id': appId,
        'name': name,
        'target_path': targetPath,
        'url': url,
        'platform': platform,
      };

  factory FavoriteApp.fromJson(Map<String, dynamic> json) {
    final rawType = (json['type'] as String? ?? 'app').trim().toLowerCase();
    final isWebEntry = rawType == 'web';
    return FavoriteApp(
      type: isWebEntry ? 'web' : 'app',
      appId: (json['app_id'] as String? ?? '').trim(),
      name: (json['name'] as String? ?? (isWebEntry ? 'Página Web' : 'Aplicación'))
          .trim(),
      targetPath: (json['target_path'] as String? ?? '').trim(),
      url: (json['url'] as String? ?? '').trim(),
      platform: (json['platform'] as String? ?? 'SYSTEM').trim().toUpperCase(),
    );
  }

  /// Valida en cliente (defensa en profundidad) que la ruta de aplicación no contenga
  /// patrones maliciosos (`..`, UNC `\\`, metacaracteres de shell) permitiendo apps Win32,
  /// AppData y Microsoft Store / UWP (`shell:AppsFolder\...`, como Spotify o WhatsApp).
  static bool isTargetPathSafe(String path) {
    final trimmed = path.trim();
    if (trimmed.isEmpty) return true;
    if (trimmed.length > 512) return false;
    if (trimmed.contains('..') || trimmed.startsWith(r'\\')) {
      return false;
    }
    const forbidden = ['\r', '\n', '\x00', '|', ';', '&', '`', r'$'];
    for (final ch in forbidden) {
      if (trimmed.contains(ch)) return false;
    }

    final lower = trimmed.toLowerCase();
    // Permitir aplicaciones de Microsoft Store / UWP devueltas por Get-StartApps
    if (lower.startsWith('shell:appsfolder\\')) {
      final aumid = trimmed.substring('shell:appsfolder\\'.length).trim();
      return aumid.isNotEmpty;
    }

    // Permitir accesos directos, ejecutables tradicionales y ClickOnce (.appref-ms)
    return lower.endsWith('.lnk') ||
        lower.endsWith('.exe') ||
        lower.endsWith('.appref-ms');
  }

  /// Normaliza y valida estrictamente una URL web (solo http/https, autocompletando https://).
  /// Bloquea esquemas peligrosos como `file://`, `javascript:`, `cmd:`, `ms-msdt:`, etc.
  static String normalizeAndValidateWebUrl(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError('La URL no puede estar vacía.');
    }
    if (trimmed.length > 2048) {
      throw ArgumentError('La URL excede la longitud máxima permitida (2048).');
    }
    if (trimmed.contains(' ')) {
      throw ArgumentError('La URL no puede contener espacios.');
    }
    for (final code in trimmed.codeUnits) {
      if (code < 32 || code == 127) {
        throw ArgumentError('La URL contiene caracteres de control prohibidos.');
      }
    }

    final hasExplicitScheme = RegExp(r'^[a-zA-Z][a-zA-Z0-9+\-.]*:').hasMatch(trimmed);
    final candidate = hasExplicitScheme ? trimmed : 'https://$trimmed';

    final uri = Uri.tryParse(candidate);
    if (uri == null) {
      throw ArgumentError('Formato de URL inválido.');
    }
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      throw ArgumentError(
          'Esquema no permitido ("$scheme"). Solo se admiten enlaces http o https.');
    }
    if (uri.host.isEmpty || uri.host.contains(' ')) {
      throw ArgumentError('La URL debe incluir un dominio válido (ej. youtube.com).');
    }
    return candidate;
  }
}

class FavoriteAppsService {
  static const String keyFavoritesByHost = 'rc_favorite_apps_by_host_v1';

  final SecureStorageAdapter _storage;

  FavoriteAppsService({required SecureStorageAdapter storage})
      : _storage = storage;

  String _normalizeHostKey(String hostId) {
    final clean = hostId.trim();
    return clean.isEmpty ? 'default_host' : clean;
  }

  Future<Map<String, List<FavoriteApp>>> _readAllMap() async {
    final raw = await _storage.read(keyFavoritesByHost);
    if (raw == null || raw.trim().isEmpty) {
      return {};
    }

    try {
      final decoded = json.decode(raw);
      if (decoded is! Map<String, dynamic>) {
        return {};
      }
      final result = <String, List<FavoriteApp>>{};
      for (final entry in decoded.entries) {
        final list = entry.value;
        if (list is List) {
          result[entry.key] = list
              .whereType<Map<String, dynamic>>()
              .map(FavoriteApp.fromJson)
              .where((item) {
            if (item.name.isEmpty) return false;
            if (item.isWeb) return item.url.isNotEmpty;
            return item.appId.isNotEmpty || item.targetPath.isNotEmpty;
          }).toList();
        }
      }
      return result;
    } catch (_) {
      return {};
    }
  }

  Future<void> _writeAllMap(Map<String, List<FavoriteApp>> data) async {
    final serializable = <String, dynamic>{};
    for (final entry in data.entries) {
      serializable[entry.key] = entry.value.map((a) => a.toJson()).toList();
    }
    await _storage.write(keyFavoritesByHost, json.encode(serializable));
  }

  /// Devuelve las aplicaciones y webs favoritas guardadas para el `hostId` indicado.
  Future<List<FavoriteApp>> getFavorites(String hostId) async {
    final map = await _readAllMap();
    final key = _normalizeHostKey(hostId);
    return List<FavoriteApp>.unmodifiable(map[key] ?? const []);
  }

  /// Comprueba si una aplicación o web ya está fijada en el Acceso Rápido del `hostId`.
  Future<bool> isFavorite(
    String hostId, {
    String? appId,
    String? name,
    String? targetPath,
    String? url,
  }) async {
    final list = await getFavorites(hostId);
    return _findIndex(
          list,
          appId: appId,
          name: name,
          targetPath: targetPath,
          url: url,
        ) >=
        0;
  }

  /// Añade o actualiza una aplicación o página web en el Acceso Rápido del `hostId`.
  /// Lanza `ArgumentError` si viola la política Zero-Trust o faltan campos obligatorios.
  Future<List<FavoriteApp>> addFavorite(String hostId, FavoriteApp app) async {
    final cleanName = app.name.trim();
    if (cleanName.isEmpty) {
      throw ArgumentError('El nombre no puede estar vacío.');
    }

    late final FavoriteApp sanitized;
    if (app.isWeb) {
      final validUrl = FavoriteApp.normalizeAndValidateWebUrl(app.url);
      sanitized = FavoriteApp(
        type: 'web',
        appId: 'web_${validUrl.toLowerCase().hashCode}',
        name: cleanName,
        targetPath: '',
        url: validUrl,
        platform: 'WEB',
      );
    } else {
      final cleanId = app.appId.trim();
      final cleanPath = app.targetPath.trim();

      if (cleanId.isEmpty && cleanPath.isEmpty) {
        throw ArgumentError(
            'Debe indicarse un identificador de aplicación o ruta válida.');
      }
      if (cleanPath.isNotEmpty && !FavoriteApp.isTargetPathSafe(cleanPath)) {
        throw ArgumentError(
            'Ruta de aplicación no permitida por política Zero-Trust.');
      }

      sanitized = FavoriteApp(
        type: 'app',
        appId: cleanId.isNotEmpty ? cleanId : cleanName.toLowerCase(),
        name: cleanName,
        targetPath: cleanPath,
        url: '',
        platform: app.platform.trim().isEmpty
            ? 'SYSTEM'
            : app.platform.trim().toUpperCase(),
      );
    }

    final map = await _readAllMap();
    final key = _normalizeHostKey(hostId);
    final list = List<FavoriteApp>.from(map[key] ?? const []);

    final existingIdx = _findIndex(
      list,
      appId: sanitized.appId,
      name: sanitized.name,
      targetPath: sanitized.targetPath,
      url: sanitized.url,
    );

    if (existingIdx >= 0) {
      list[existingIdx] = sanitized;
    } else {
      list.add(sanitized);
    }

    map[key] = list;
    await _writeAllMap(map);
    return List<FavoriteApp>.unmodifiable(list);
  }

  /// Conveniencia para añadir una página web directamente al Acceso Rápido.
  Future<List<FavoriteApp>> addFavoriteWeb(
    String hostId, {
    required String name,
    required String url,
  }) async {
    return addFavorite(
      hostId,
      FavoriteApp(
        type: 'web',
        name: name.trim(),
        url: url.trim(),
      ),
    );
  }

  /// Elimina una aplicación o web del Acceso Rápido del `hostId`.
  Future<List<FavoriteApp>> removeFavorite(
    String hostId, {
    String? appId,
    String? name,
    String? targetPath,
    String? url,
  }) async {
    final map = await _readAllMap();
    final key = _normalizeHostKey(hostId);
    final list = List<FavoriteApp>.from(map[key] ?? const []);

    final idx = _findIndex(
      list,
      appId: appId,
      name: name,
      targetPath: targetPath,
      url: url,
    );
    if (idx >= 0) {
      list.removeAt(idx);
      map[key] = list;
      await _writeAllMap(map);
    }

    return List<FavoriteApp>.unmodifiable(list);
  }

  /// Alterna (añade o quita) un elemento en el Acceso Rápido y retorna la lista actualizada.
  Future<List<FavoriteApp>> toggleFavorite(
    String hostId,
    FavoriteApp app,
  ) async {
    final exists = await isFavorite(
      hostId,
      appId: app.appId,
      name: app.name,
      targetPath: app.targetPath,
      url: app.url,
    );
    if (exists) {
      return removeFavorite(
        hostId,
        appId: app.appId,
        name: app.name,
        targetPath: app.targetPath,
        url: app.url,
      );
    }
    return addFavorite(hostId, app);
  }

  /// Limpia todos los accesos rápidos de un `hostId`.
  Future<void> clearFavorites(String hostId) async {
    final map = await _readAllMap();
    final key = _normalizeHostKey(hostId);
    if (map.remove(key) != null) {
      await _writeAllMap(map);
    }
  }

  /// Reordena persistentemente los accesos rápidos del `hostId` moviendo
  /// el elemento de `oldIndex` a `newIndex`.
  Future<List<FavoriteApp>> reorderFavorites(
    String hostId,
    int oldIndex,
    int newIndex,
  ) async {
    final map = await _readAllMap();
    final key = _normalizeHostKey(hostId);
    final list = List<FavoriteApp>.from(map[key] ?? const []);
    if (list.length < 2) {
      return List<FavoriteApp>.unmodifiable(list);
    }
    if (oldIndex < 0 || oldIndex >= list.length) {
      throw RangeError.index(oldIndex, list, 'oldIndex');
    }
    final targetIndex = newIndex.clamp(0, list.length - 1);
    if (oldIndex == targetIndex) {
      return List<FavoriteApp>.unmodifiable(list);
    }

    final moved = list.removeAt(oldIndex);
    list.insert(targetIndex, moved);
    map[key] = list;
    await _writeAllMap(map);
    return List<FavoriteApp>.unmodifiable(list);
  }

  /// Guarda explícitamente el orden de la lista de favoritos de un `hostId`.
  Future<List<FavoriteApp>> saveFavoritesOrder(
    String hostId,
    List<FavoriteApp> ordered,
  ) async {
    final map = await _readAllMap();
    final key = _normalizeHostKey(hostId);
    final seen = <String>{};
    final cleaned = <FavoriteApp>[];
    for (final item in ordered) {
      if (seen.add(item.uniqueKey)) {
        cleaned.add(item);
      }
    }
    map[key] = cleaned;
    await _writeAllMap(map);
    return List<FavoriteApp>.unmodifiable(cleaned);
  }

  int _findIndex(
    List<FavoriteApp> list, {
    String? appId,
    String? name,
    String? targetPath,
    String? url,
  }) {
    final normId = appId?.trim().toLowerCase() ?? '';
    final normPath = targetPath?.trim().toLowerCase() ?? '';
    final normUrl = url?.trim().toLowerCase() ?? '';
    final normName = name?.trim().toLowerCase() ?? '';

    return list.indexWhere((item) {
      if (normUrl.isNotEmpty &&
          item.isWeb &&
          item.url.trim().toLowerCase() == normUrl) {
        return true;
      }
      if (normId.isNotEmpty && item.appId.trim().toLowerCase() == normId) {
        return true;
      }
      if (normPath.isNotEmpty &&
          item.targetPath.trim().toLowerCase() == normPath) {
        return true;
      }
      if (normName.isNotEmpty && item.name.trim().toLowerCase() == normName) {
        return true;
      }
      return false;
    });
  }
}
