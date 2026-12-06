/// Servicio de persistencia del fondo de pantalla personalizado de la app.
/// Guarda ruta local privada, nivel de oscurecimiento (velo oscuro para legibilidad)
/// y desenfoque opcional usando SecureStorageAdapter (puro Dart, testeable sin Flutter).
library;

import 'dart:convert';

import '../crypto/key_manager.dart';

class WallpaperConfig {
  final String? imagePath;
  final double dimOpacity;
  final double blurSigma;

  const WallpaperConfig({
    this.imagePath,
    this.dimOpacity = 0.68,
    this.blurSigma = 0.0,
  });

  static const WallpaperConfig defaultConfig = WallpaperConfig(
    imagePath: null,
    dimOpacity: 0.68,
    blurSigma: 0.0,
  );

  bool get hasCustomWallpaper =>
      imagePath != null && imagePath!.trim().isNotEmpty;

  WallpaperConfig copyWith({
    String? imagePath,
    bool clearImage = false,
    double? dimOpacity,
    double? blurSigma,
  }) {
    return WallpaperConfig(
      imagePath: clearImage ? null : (imagePath ?? this.imagePath),
      dimOpacity: (dimOpacity ?? this.dimOpacity).clamp(0.25, 0.92),
      blurSigma: (blurSigma ?? this.blurSigma).clamp(0.0, 12.0),
    );
  }

  Map<String, dynamic> toJson() => {
        'image_path': imagePath,
        'dim_opacity': dimOpacity,
        'blur_sigma': blurSigma,
      };

  factory WallpaperConfig.fromJson(Map<String, dynamic> json) {
    final rawPath = (json['image_path'] as String?)?.trim();
    final rawDim = (json['dim_opacity'] as num?)?.toDouble() ?? 0.68;
    final rawBlur = (json['blur_sigma'] as num?)?.toDouble() ?? 0.0;
    return WallpaperConfig(
      imagePath: (rawPath != null && rawPath.isNotEmpty) ? rawPath : null,
      dimOpacity: rawDim.clamp(0.25, 0.92),
      blurSigma: rawBlur.clamp(0.0, 12.0),
    );
  }
}

class WallpaperService {
  static const String keyWallpaperConfig = 'rc_app_wallpaper_config_v1';

  final SecureStorageAdapter _storage;

  WallpaperService({required SecureStorageAdapter storage})
      : _storage = storage;

  Future<WallpaperConfig> loadConfig() async {
    final raw = await _storage.read(keyWallpaperConfig);
    if (raw == null || raw.trim().isEmpty) {
      return WallpaperConfig.defaultConfig;
    }
    try {
      final decoded = json.decode(raw);
      if (decoded is Map<String, dynamic>) {
        return WallpaperConfig.fromJson(decoded);
      }
    } catch (_) {}
    return WallpaperConfig.defaultConfig;
  }

  Future<WallpaperConfig> saveConfig(WallpaperConfig config) async {
    final normalized = config.copyWith(
      dimOpacity: config.dimOpacity,
      blurSigma: config.blurSigma,
    );
    await _storage.write(keyWallpaperConfig, json.encode(normalized.toJson()));
    return normalized;
  }

  Future<WallpaperConfig> setWallpaperPath(String path) async {
    final clean = path.trim();
    if (clean.isEmpty) {
      throw ArgumentError('La ruta de la imagen de fondo no puede estar vacía.');
    }
    final current = await loadConfig();
    return saveConfig(current.copyWith(imagePath: clean));
  }

  Future<WallpaperConfig> setDimOpacity(double opacity) async {
    final current = await loadConfig();
    return saveConfig(current.copyWith(dimOpacity: opacity));
  }

  Future<WallpaperConfig> setBlurSigma(double blur) async {
    final current = await loadConfig();
    return saveConfig(current.copyWith(blurSigma: blur));
  }

  Future<WallpaperConfig> resetWallpaper() async {
    await _storage.delete(keyWallpaperConfig);
    return WallpaperConfig.defaultConfig;
  }
}
