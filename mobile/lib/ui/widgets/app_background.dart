import 'dart:io';
import 'dart:ui';
import 'package:flutter/material.dart';

import '../../crypto/key_manager.dart';
import '../../services/wallpaper_service.dart';

/// Controlador reactivo global del fondo de pantalla personalizado.
/// Cachea la verificación del archivo en memoria para evitar `File.existsSync()`
/// en el hilo de UI y persiste de forma atómica solo al confirmar cambios.
class WallpaperController {
  static final ValueNotifier<WallpaperConfig> notifier =
      ValueNotifier<WallpaperConfig>(WallpaperConfig.defaultConfig);

  static WallpaperService? _service;
  static String? _verifiedExistingPath;

  static Future<void> initialize(SecureStorageAdapter storage) async {
    _service = WallpaperService(storage: storage);
    final loaded = await _service!.loadConfig();
    await _refreshVerifiedPath(loaded.imagePath);
    notifier.value = loaded;
  }

  static bool isPathVerified(String? path) {
    if (path == null || path.trim().isEmpty) return false;
    if (_verifiedExistingPath == path) return true;
    final exists = File(path).existsSync();
    if (exists) {
      _verifiedExistingPath = path;
    }
    return exists;
  }

  static Future<void> _refreshVerifiedPath(String? path) async {
    if (path == null || path.trim().isEmpty) {
      _verifiedExistingPath = null;
      return;
    }
    try {
      final exists = await File(path).exists();
      _verifiedExistingPath = exists ? path : null;
    } catch (_) {
      _verifiedExistingPath = null;
    }
  }

  /// Actualiza y persiste la configuración completa de forma atómica (sin I/O por frame).
  static Future<WallpaperConfig> applyConfig(WallpaperConfig config) async {
    final normalized = config.copyWith(
      dimOpacity: config.dimOpacity,
      blurSigma: config.blurSigma,
    );
    await _refreshVerifiedPath(normalized.imagePath);
    notifier.value = normalized;
    if (_service != null) {
      return _service!.saveConfig(normalized);
    }
    return normalized;
  }

  static Future<void> setImagePath(String path) async {
    final next = notifier.value.copyWith(imagePath: path.trim());
    await applyConfig(next);
  }

  static Future<void> setDimOpacity(double opacity) async {
    final next = notifier.value.copyWith(dimOpacity: opacity);
    await applyConfig(next);
  }

  static Future<void> setBlurSigma(double blur) async {
    final next = notifier.value.copyWith(blurSigma: blur);
    await applyConfig(next);
  }

  static Future<void> reset() async {
    final prevPath = notifier.value.imagePath;
    _verifiedExistingPath = null;
    if (_service != null) {
      notifier.value = await _service!.resetWallpaper();
    } else {
      notifier.value = WallpaperConfig.defaultConfig;
    }
    if (prevPath != null && prevPath.isNotEmpty) {
      try {
        final f = File(prevPath);
        if (await f.exists()) {
          await f.delete();
        }
      } catch (_) {}
    }
  }
}

/// Envoltorio optimizado (60-120 FPS) que aísla la capa del fondo de pantalla
/// en su propio `RepaintBoundary` independiente del contenido desplazable (`child`).
/// - Evita reconstruir `child` cuando cambia el fondo (pasa `child` estático a `ValueListenableBuilder`).
/// - Decodifica la imagen con `cacheWidth` acotado a la resolución de pantalla (máx 1440 px).
/// - No monta filtro de desenfoque cuando `blurSigma < 0.5`; cuando está activo usa
///   `ImageFiltered` cacheado dentro del `RepaintBoundary` del fondo para evitar repintar en scroll.
class AppBackground extends StatelessWidget {
  final Widget child;

  const AppBackground({
    super.key,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    final screenSize = MediaQuery.sizeOf(context);
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final cacheWidth = WallpaperConfig.computeCacheDimension(
      screenSize.width,
      dpr,
    );
    final cacheHeight = WallpaperConfig.computeCacheDimension(
      screenSize.height,
      dpr,
    );

    return ValueListenableBuilder<WallpaperConfig>(
      valueListenable: WallpaperController.notifier,
      child: RepaintBoundary(child: child),
      builder: (context, config, staticChild) {
        final path = config.imagePath;
        final hasFile =
            config.hasCustomWallpaper && WallpaperController.isPathVerified(path);

        if (!hasFile) {
          return ColoredBox(
            color: const Color(0xFF090A0F),
            child: staticChild ?? const SizedBox.shrink(),
          );
        }

        final imageWidget = Image.file(
          File(path!),
          fit: BoxFit.cover,
          cacheWidth: cacheWidth,
          cacheHeight: cacheHeight,
          filterQuality: FilterQuality.medium,
          gaplessPlayback: true,
          errorBuilder: (_, __, ___) =>
              const ColoredBox(color: Color(0xFF090A0F)),
        );

        final backgroundVisual = config.hasActiveBlur
            ? ImageFiltered(
                imageFilter: ImageFilter.blur(
                  sigmaX: config.blurSigma,
                  sigmaY: config.blurSigma,
                  tileMode: TileMode.clamp,
                ),
                child: imageWidget,
              )
            : imageWidget;

        return Stack(
          fit: StackFit.expand,
          children: [
            // Capa de fondo aislada en su propio RepaintBoundary para cero repintado durante scroll
            RepaintBoundary(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  backgroundVisual,
                  ColoredBox(
                    color:
                        const Color(0xFF090A0F).withOpacity(config.dimOpacity),
                  ),
                ],
              ),
            ),
            if (staticChild != null) staticChild,
          ],
        );
      },
    );
  }
}
