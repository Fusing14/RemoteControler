/// Servicio de persistencia local para "Mis Aplicaciones / Acceso Rápido".
/// Almacena las aplicaciones favoritas por cada ordenador vinculado (`hostId`),
/// permitiendo lanzarlas con un solo toque mediante el contrato Zero-Trust `APP_LAUNCH`.
library;

import 'dart:convert';

import '../crypto/key_manager.dart';

/// Modelo inmutable de una aplicación fijada en el panel de Acceso Rápido.
class FavoriteApp {
  final String appId;
  final String name;
  final String targetPath;
  final String platform;

  const FavoriteApp({
    required this.appId,
    required this.name,
    required this.targetPath,
    this.platform = 'SYSTEM',
  });

  /// Clave normalizada para deduplicación y búsqueda segura.
  String get uniqueKey {
    if (appId.trim().isNotEmpty) {
      return 'id:${appId.trim().toLowerCase()}';
    }
    if (targetPath.trim().isNotEmpty) {
      return 'path:${targetPath.trim().toLowerCase()}';
    }
    return 'name:${name.trim().toLowerCase()}';
  }

  /// Construye el payload validado compatible con `AppLaunchPayload` del Host.
  Map<String, dynamic> toLaunchPayload() {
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
        'app_id': appId,
        'name': name,
        'target_path': targetPath,
        'platform': platform,
      };

  factory FavoriteApp.fromJson(Map<String, dynamic> json) => FavoriteApp(
        appId: (json['app_id'] as String? ?? '').trim(),
        name: (json['name'] as String? ?? 'Aplicación').trim(),
        targetPath: (json['target_path'] as String? ?? '').trim(),
        platform: (json['platform'] as String? ?? 'SYSTEM').trim().toUpperCase(),
      );

  /// Valida en cliente (defensa en profundidad) que la ruta no contenga patrones inseguros.
  static bool isTargetPathSafe(String path) {
    final trimmed = path.trim();
    if (trimmed.isEmpty) return true;
    if (trimmed.contains('..') || trimmed.startsWith(r'\\')) {
      return false;
    }
    const forbidden = ['\r', '\n', '\x00', '|', ';', '&', '`'];
    for (final ch in forbidden) {
      if (trimmed.contains(ch)) return false;
    }
    final lower = trimmed.toLowerCase();
    return lower.endsWith('.lnk') || lower.endsWith('.exe');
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
              .where((app) =>
                  app.name.isNotEmpty &&
                  (app.appId.isNotEmpty || app.targetPath.isNotEmpty))
              .toList();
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

  /// Devuelve las aplicaciones favoritas guardadas para el `hostId` indicado.
  Future<List<FavoriteApp>> getFavorites(String hostId) async {
    final map = await _readAllMap();
    final key = _normalizeHostKey(hostId);
    return List<FavoriteApp>.unmodifiable(map[key] ?? const []);
  }

  /// Comprueba si una aplicación ya está fijada en el Acceso Rápido del `hostId`.
  Future<bool> isFavorite(
    String hostId, {
    String? appId,
    String? name,
    String? targetPath,
  }) async {
    final list = await getFavorites(hostId);
    return _findIndex(list, appId: appId, name: name, targetPath: targetPath) >=
        0;
  }

  /// Añade o actualiza una aplicación en el Acceso Rápido del `hostId`.
  /// Lanza `ArgumentError` si la ruta viola la política Zero-Trust o faltan identificadores.
  Future<List<FavoriteApp>> addFavorite(String hostId, FavoriteApp app) async {
    final cleanName = app.name.trim();
    final cleanId = app.appId.trim();
    final cleanPath = app.targetPath.trim();

    if (cleanName.isEmpty) {
      throw ArgumentError('El nombre de la aplicación no puede estar vacío.');
    }
    if (cleanId.isEmpty && cleanPath.isEmpty) {
      throw ArgumentError(
          'Debe indicarse un appId o una ruta targetPath válida.');
    }
    if (cleanPath.isNotEmpty && !FavoriteApp.isTargetPathSafe(cleanPath)) {
      throw ArgumentError(
          'Ruta de aplicación no permitida por política Zero-Trust (solo .lnk/.exe locales sin metacaracteres).');
    }

    final sanitized = FavoriteApp(
      appId: cleanId.isNotEmpty ? cleanId : cleanName.toLowerCase(),
      name: cleanName,
      targetPath: cleanPath,
      platform: app.platform.trim().isEmpty
          ? 'SYSTEM'
          : app.platform.trim().toUpperCase(),
    );

    final map = await _readAllMap();
    final key = _normalizeHostKey(hostId);
    final list = List<FavoriteApp>.from(map[key] ?? const []);

    final existingIdx = _findIndex(
      list,
      appId: sanitized.appId,
      name: sanitized.name,
      targetPath: sanitized.targetPath,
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

  /// Elimina una aplicación del Acceso Rápido del `hostId`.
  Future<List<FavoriteApp>> removeFavorite(
    String hostId, {
    String? appId,
    String? name,
    String? targetPath,
  }) async {
    final map = await _readAllMap();
    final key = _normalizeHostKey(hostId);
    final list = List<FavoriteApp>.from(map[key] ?? const []);

    final idx =
        _findIndex(list, appId: appId, name: name, targetPath: targetPath);
    if (idx >= 0) {
      list.removeAt(idx);
      map[key] = list;
      await _writeAllMap(map);
    }

    return List<FavoriteApp>.unmodifiable(list);
  }

  /// Alterna (añade o quita) una aplicación en el Acceso Rápido y retorna la lista actualizada.
  Future<List<FavoriteApp>> toggleFavorite(
    String hostId,
    FavoriteApp app,
  ) async {
    final exists = await isFavorite(
      hostId,
      appId: app.appId,
      name: app.name,
      targetPath: app.targetPath,
    );
    if (exists) {
      return removeFavorite(
        hostId,
        appId: app.appId,
        name: app.name,
        targetPath: app.targetPath,
      );
    }
    return addFavorite(hostId, app);
  }

  /// Limpia todas las aplicaciones rápidas de un `hostId`.
  Future<void> clearFavorites(String hostId) async {
    final map = await _readAllMap();
    final key = _normalizeHostKey(hostId);
    if (map.remove(key) != null) {
      await _writeAllMap(map);
    }
  }

  int _findIndex(
    List<FavoriteApp> list, {
    String? appId,
    String? name,
    String? targetPath,
  }) {
    final normId = appId?.trim().toLowerCase() ?? '';
    final normPath = targetPath?.trim().toLowerCase() ?? '';
    final normName = name?.trim().toLowerCase() ?? '';

    return list.indexWhere((item) {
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
