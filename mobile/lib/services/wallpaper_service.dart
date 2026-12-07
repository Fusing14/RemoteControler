/// Servicio de persistencia del fondo de pantalla personalizado de la app.
/// Guarda únicamente la ruta local del archivo optimizado (nunca Base64),
/// nivel de oscurecimiento y desenfoque opcional usando SecureStorageAdapter
/// (puro Dart, testeable sin Flutter).
library;

import 'dart:convert';
import 'dart:math' as math;

import '../crypto/key_manager.dart';

class WallpaperConfig {
  static const int maxImageDimension = 1440;
  static const int pickerImageQuality = 88;
  static const double minDimOpacity = 0.25;
  static const double maxDimOpacity = 0.92;
  static const double minActiveBlurSigma = 0.5;
  static const double maxBlurSigma = 12.0;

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

  /// Solo activa desenfoque real cuando sigma >= 0.5 para evitar montar
  /// filtros GPU innecesarios en el árbol de widgets.
  bool get hasActiveBlur => blurSigma >= minActiveBlurSigma;

  /// Calcula un `cacheWidth`/`cacheHeight` óptimo para decodificar imágenes
  /// sin cargar fotos de 12-48 MP completas en RAM.
  static int computeCacheDimension(
    double logicalExtent,
    double devicePixelRatio, {
    int maxPx = maxImageDimension,
  }) {
    if (!logicalExtent.isFinite || logicalExtent <= 0) {
      return math.min(720, maxPx);
    }
    final safeDpr =
        (devicePixelRatio.isFinite && devicePixelRatio > 0)
            ? devicePixelRatio.clamp(1.0, 3.0)
            : 1.0;
    final raw = (logicalExtent * safeDpr).round();
    return raw.clamp(128, maxPx);
  }

  WallpaperConfig copyWith({
    String? imagePath,
    bool clearImage = false,
    double? dimOpacity,
    double? blurSigma,
  }) {
    return WallpaperConfig(
      imagePath: clearImage ? null : (imagePath ?? this.imagePath),
      dimOpacity:
          (dimOpacity ?? this.dimOpacity).clamp(minDimOpacity, maxDimOpacity),
      blurSigma: (blurSigma ?? this.blurSigma).clamp(0.0, maxBlurSigma),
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
      dimOpacity: rawDim.clamp(minDimOpacity, maxDimOpacity),
      blurSigma: rawBlur.clamp(0.0, maxBlurSigma),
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
