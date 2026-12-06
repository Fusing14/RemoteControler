import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';

import '../../services/wallpaper_service.dart';
import 'app_background.dart';

/// Hoja modal discreta de Ajustes de Fondo de Pantalla.
/// Permite elegir una imagen desde la galería (copiada localmente al directorio privado de la app),
/// ajustar el nivel de oscurecimiento y desenfoque suave para máxima legibilidad,
/// o restablecer el fondo oscuro por defecto en un toque.
class WallpaperSettingsSheet extends StatefulWidget {
  const WallpaperSettingsSheet({super.key});

  static Future<void> show(BuildContext context) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF141824),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => const WallpaperSettingsSheet(),
    );
  }

  @override
  State<WallpaperSettingsSheet> createState() => _WallpaperSettingsSheetState();
}

class _WallpaperSettingsSheetState extends State<WallpaperSettingsSheet> {
  final ImagePicker _picker = ImagePicker();
  bool _isBusy = false;

  Future<void> _pickWallpaperFromGallery() async {
    setState(() => _isBusy = true);
    try {
      final picked = await _picker.pickImage(
        source: ImageSource.gallery,
        imageQuality: 90,
      );
      if (picked == null) return;

      final docsDir = await getApplicationDocumentsDirectory();
      final lower = picked.path.toLowerCase();
      String ext = 'jpg';
      if (lower.endsWith('.png')) {
        ext = 'png';
      } else if (lower.endsWith('.webp')) {
        ext = 'webp';
      } else if (lower.endsWith('.jpeg')) {
        ext = 'jpeg';
      }

      final previousPath = WallpaperController.notifier.value.imagePath;
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final destPath =
          '${docsDir.path}${Platform.pathSeparator}securedeck_wallpaper_$stamp.$ext';

      final copied = await File(picked.path).copy(destPath);
      await WallpaperController.setImagePath(copied.path);

      // Limpiar archivo anterior para evitar acumular copias antiguas
      if (previousPath != null &&
          previousPath.isNotEmpty &&
          previousPath != copied.path) {
        try {
          final oldFile = File(previousPath);
          if (await oldFile.exists()) {
            await oldFile.delete();
          }
        } catch (_) {}
      }

      HapticFeedback.lightImpact();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            backgroundColor: Color(0xFF10B981),
            content: Text(
              'Fondo de pantalla actualizado.',
              style:
                  TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
            ),
            duration: Duration(seconds: 2),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: const Color(0xFFEF4444),
            content: Text(
              'No se pudo cargar la imagen: ${e.toString().replaceAll('Exception: ', '')}',
            ),
            duration: const Duration(seconds: 3),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isBusy = false);
      }
    }
  }

  Future<void> _resetWallpaper() async {
    HapticFeedback.selectionClick();
    setState(() => _isBusy = true);
    try {
      await WallpaperController.reset();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            backgroundColor: Color(0xFF1E2436),
            content: Text(
              'Fondo oscuro por defecto restablecido.',
              style: TextStyle(color: Colors.white),
            ),
            duration: Duration(seconds: 2),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isBusy = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: ValueListenableBuilder<WallpaperConfig>(
        valueListenable: WallpaperController.notifier,
        builder: (context, config, _) {
          final hasWallpaper = config.hasCustomWallpaper &&
              File(config.imagePath!).existsSync();

          return SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                      color: Colors.white24,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                const Row(
                  children: [
                    Icon(Icons.wallpaper_rounded,
                        color: Color(0xFF6366F1), size: 22),
                    SizedBox(width: 10),
                    Text(
                      'Fondo de Pantalla',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                const Text(
                  'Elige una imagen de tu galería. Se aplica un velo oscuro automático para mantener todos los botones legibles.',
                  style: TextStyle(color: Color(0xFF94A3B8), fontSize: 12.5),
                ),
                const SizedBox(height: 16),

                // Previsualización compacta
                Container(
                  height: 92,
                  width: double.infinity,
                  clipBehavior: Clip.antiAlias,
                  decoration: BoxDecoration(
                    color: const Color(0xFF090A0F),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: const Color(0xFF232A3E)),
                  ),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      if (hasWallpaper)
                        Image.file(
                          File(config.imagePath!),
                          fit: BoxFit.cover,
                          gaplessPlayback: true,
                        ),
                      if (hasWallpaper)
                        ColoredBox(
                          color: const Color(0xFF090A0F)
                              .withOpacity(config.dimOpacity),
                        ),
                      Center(
                        child: Text(
                          hasWallpaper
                              ? 'Vista previa con velo (${(config.dimOpacity * 100).round()}%)'
                              : 'Fondo oscuro por defecto activo',
                          style: const TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.w700,
                            fontSize: 13,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),

                // Botón principal de selección desde galería
                SizedBox(
                  width: double.infinity,
                  height: 48,
                  child: ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF6366F1),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                    icon: _isBusy
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          )
                        : const Icon(Icons.photo_library_rounded,
                            color: Colors.white, size: 20),
                    label: Text(
                      hasWallpaper
                          ? 'Cambiar imagen desde galería'
                          : 'Elegir imagen desde galería',
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    onPressed: _isBusy ? null : _pickWallpaperFromGallery,
                  ),
                ),

                if (hasWallpaper) ...[
                  const SizedBox(height: 16),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text(
                        'Oscurecimiento (legibilidad)',
                        style: TextStyle(
                            color: Color(0xFFCBD5E1),
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600),
                      ),
                      Text(
                        '${(config.dimOpacity * 100).round()}%',
                        style: const TextStyle(
                            color: Color(0xFF818CF8),
                            fontSize: 12.5,
                            fontWeight: FontWeight.bold),
                      ),
                    ],
                  ),
                  SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      activeTrackColor: const Color(0xFF6366F1),
                      inactiveTrackColor: const Color(0xFF232A3E),
                      thumbColor: Colors.white,
                    ),
                    child: Slider(
                      value: config.dimOpacity.clamp(0.30, 0.90),
                      min: 0.30,
                      max: 0.90,
                      divisions: 12,
                      onChanged: (v) {
                        WallpaperController.setDimOpacity(v);
                      },
                    ),
                  ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text(
                        'Desenfoque suave',
                        style: TextStyle(
                            color: Color(0xFFCBD5E1),
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600),
                      ),
                      Text(
                        config.blurSigma < 0.2
                            ? 'Sin desenfoque'
                            : '${config.blurSigma.toStringAsFixed(1)} px',
                        style: const TextStyle(
                            color: Color(0xFF818CF8),
                            fontSize: 12.5,
                            fontWeight: FontWeight.bold),
                      ),
                    ],
                  ),
                  SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      activeTrackColor: const Color(0xFF6366F1),
                      inactiveTrackColor: const Color(0xFF232A3E),
                      thumbColor: Colors.white,
                    ),
                    child: Slider(
                      value: config.blurSigma.clamp(0.0, 10.0),
                      min: 0.0,
                      max: 10.0,
                      divisions: 10,
                      onChanged: (v) {
                        WallpaperController.setBlurSigma(v);
                      },
                    ),
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    height: 48,
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: const Color(0xFFEF4444),
                        side: const BorderSide(color: Color(0xFFEF4444)),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      icon: const Icon(Icons.restore_rounded, size: 20),
                      label: const Text(
                        'Restablecer fondo por defecto',
                        style: TextStyle(fontWeight: FontWeight.bold),
                      ),
                      onPressed: _isBusy ? null : _resetWallpaper,
                    ),
                  ),
                ],
              ],
            ),
          );
        },
      ),
    );
  }
}
