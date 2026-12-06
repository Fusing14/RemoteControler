import 'dart:io';
import 'dart:ui';
import 'package:flutter/material.dart';

import '../../crypto/key_manager.dart';
import '../../services/wallpaper_service.dart';

/// Controlador reactivo global del fondo de pantalla personalizado.
/// Permite actualizar todas las pantallas en tiempo real sin parpadeos.
class WallpaperController {
  static final ValueNotifier<WallpaperConfig> notifier =
      ValueNotifier<WallpaperConfig>(WallpaperConfig.defaultConfig);

  static WallpaperService? _service;

  static Future<void> initialize(SecureStorageAdapter storage) async {
    _service = WallpaperService(storage: storage);
    notifier.value = await _service!.loadConfig();
  }

  static Future<void> setImagePath(String path) async {
    if (_service != null) {
      notifier.value = await _service!.setWallpaperPath(path);
    } else {
      notifier.value = notifier.value.copyWith(imagePath: path);
    }
  }

  static Future<void> setDimOpacity(double opacity) async {
    if (_service != null) {
      notifier.value = await _service!.setDimOpacity(opacity);
    } else {
      notifier.value = notifier.value.copyWith(dimOpacity: opacity);
    }
  }

  static Future<void> setBlurSigma(double blur) async {
    if (_service != null) {
      notifier.value = await _service!.setBlurSigma(blur);
    } else {
      notifier.value = notifier.value.copyWith(blurSigma: blur);
    }
  }

  static Future<void> reset() async {
    final prevPath = notifier.value.imagePath;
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

/// Envoltorio reutilizable que aplica la imagen de fondo personalizada con velo oscuro
/// de legibilidad y desenfoque suave opcional sobre cualquier pantalla.
class AppBackground extends StatelessWidget {
  final Widget child;

  const AppBackground({
    super.key,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<WallpaperConfig>(
      valueListenable: WallpaperController.notifier,
      builder: (context, config, _) {
        final path = config.imagePath;
        final hasFile = path != null && path.isNotEmpty && File(path).existsSync();

        if (!hasFile) {
          return Container(
            color: const Color(0xFF090A0F),
            child: child,
          );
        }

        return Stack(
          fit: StackFit.expand,
          children: [
            Image.file(
              File(path),
              fit: BoxFit.cover,
              gaplessPlayback: true,
              errorBuilder: (_, __, ___) =>
                  const ColoredBox(color: Color(0xFF090A0F)),
            ),
            if (config.blurSigma > 0.1)
              BackdropFilter(
                filter: ImageFilter.blur(
                  sigmaX: config.blurSigma,
                  sigmaY: config.blurSigma,
                ),
                child: const SizedBox.expand(),
              ),
            ColoredBox(
              color: const Color(0xFF090A0F).withOpacity(config.dimOpacity),
            ),
            child,
          ],
        );
      },
    );
  }
}
