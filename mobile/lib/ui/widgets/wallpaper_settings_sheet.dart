import 'dart:io';
import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';

import '../../services/wallpaper_service.dart';
import 'app_background.dart';

/// Hoja modal optimizada de Ajustes de Fondo de Pantalla (60-120 FPS, cero lag).
/// - Limita la resolución al seleccionar desde galería (`maxWidth/maxHeight: 1440`, `imageQuality: 88`)
///   y persiste el archivo optimizado en el directorio privado de la app.
/// - Aísla la previsualización y los sliders con un `ValueNotifier` local + `RepaintBoundary`:
///   arrastrar los sliders NO escribe en disco ni reconstruye `DeckScreen` ni el resto del diálogo.
/// - Persiste únicamente en `onChangeEnd` (o al restablecer/cambiar imagen).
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
  late final ValueNotifier<WallpaperConfig> _draftNotifier =
      ValueNotifier<WallpaperConfig>(WallpaperController.notifier.value);
  final ValueNotifier<bool> _isDraggingSlider = ValueNotifier<bool>(false);
  bool _isBusy = false;

  @override
  void dispose() {
    _draftNotifier.dispose();
    _isDraggingSlider.dispose();
    super.dispose();
  }

  Future<void> _pickWallpaperFromGallery() async {
    setState(() => _isBusy = true);
    try {
      // Limitar resolución directamente en el picker nativo para no decodificar fotos 12-48 MP en RAM
      final picked = await _picker.pickImage(
        source: ImageSource.gallery,
        maxWidth: WallpaperConfig.maxImageDimension.toDouble(),
        maxHeight: WallpaperConfig.maxImageDimension.toDouble(),
        imageQuality: WallpaperConfig.pickerImageQuality,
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
      final updated = _draftNotifier.value.copyWith(imagePath: copied.path);
      final saved = await WallpaperController.applyConfig(updated);
      _draftNotifier.value = saved;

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
              'Fondo de pantalla optimizado y actualizado.',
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

  Future<void> _commitDraftConfig() async {
    _isDraggingSlider.value = false;
    await WallpaperController.applyConfig(_draftNotifier.value);
  }

  Future<void> _resetWallpaper() async {
    HapticFeedback.selectionClick();
    setState(() => _isBusy = true);
    try {
      await WallpaperController.reset();
      _draftNotifier.value = WallpaperConfig.defaultConfig;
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
    final screenWidth = MediaQuery.sizeOf(context).width;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final previewCacheW = WallpaperConfig.computeCacheDimension(
      screenWidth - 40,
      dpr,
      maxPx: 960,
    );
    final previewCacheH = WallpaperConfig.computeCacheDimension(
      110,
      dpr,
      maxPx: 480,
    );

    return SafeArea(
      top: false,
      child: SingleChildScrollView(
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
              'Elige una imagen de tu galería. Se redimensiona automáticamente para máxima fluidez y se aplica un velo oscuro para mantener los botones legibles.',
              style: TextStyle(color: Color(0xFF94A3B8), fontSize: 12.5),
            ),
            const SizedBox(height: 16),

            // Previsualización aislada en su propio RepaintBoundary + ValueListenableBuilder
            RepaintBoundary(
              child: ValueListenableBuilder<WallpaperConfig>(
                valueListenable: _draftNotifier,
                builder: (context, draft, _) {
                  final hasWallpaper = draft.hasCustomWallpaper &&
                      WallpaperController.isPathVerified(draft.imagePath);

                  return ValueListenableBuilder<bool>(
                    valueListenable: _isDraggingSlider,
                    builder: (context, isDragging, __) {
                      Widget? visualLayer;
                      if (hasWallpaper) {
                        final rawImg = Image.file(
                          File(draft.imagePath!),
                          fit: BoxFit.cover,
                          cacheWidth: previewCacheW,
                          cacheHeight: previewCacheH,
                          filterQuality: isDragging
                              ? FilterQuality.low
                              : FilterQuality.medium,
                          gaplessPlayback: true,
                          errorBuilder: (_, __, ___) =>
                              const ColoredBox(color: Color(0xFF090A0F)),
                        );
                        visualLayer = draft.hasActiveBlur
                            ? ImageFiltered(
                                imageFilter: ImageFilter.blur(
                                  sigmaX: draft.blurSigma,
                                  sigmaY: draft.blurSigma,
                                  tileMode: TileMode.clamp,
                                ),
                                child: rawImg,
                              )
                            : rawImg;
                      }

                      return Container(
                        height: 104,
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
                            if (visualLayer != null) visualLayer,
                            if (hasWallpaper)
                              ColoredBox(
                                color: const Color(0xFF090A0F)
                                    .withOpacity(draft.dimOpacity),
                              ),
                            Center(
                              child: Text(
                                hasWallpaper
                                    ? 'Vista previa • Velo ${(draft.dimOpacity * 100).round()}%${draft.hasActiveBlur ? ' • Blur ${draft.blurSigma.toStringAsFixed(1)}' : ''}'
                                    : 'Fondo oscuro por defecto activo',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.w700,
                                  fontSize: 12.5,
                                ),
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  );
                },
              ),
            ),
            const SizedBox(height: 16),

            // Botón principal de selección desde galería (no depende de los sliders)
            ValueListenableBuilder<WallpaperConfig>(
              valueListenable: _draftNotifier,
              builder: (context, draft, _) {
                final hasWallpaper = draft.hasCustomWallpaper &&
                    WallpaperController.isPathVerified(draft.imagePath);

                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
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
                            '${(draft.dimOpacity * 100).round()}%',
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
                          value: draft.dimOpacity.clamp(0.30, 0.90),
                          min: 0.30,
                          max: 0.90,
                          divisions: 24,
                          onChangeStart: (_) => _isDraggingSlider.value = true,
                          onChanged: (v) {
                            // Solo estado en memoria: 0 I/O y 0 rebuild del DeckScreen
                            _draftNotifier.value =
                                draft.copyWith(dimOpacity: v);
                          },
                          onChangeEnd: (_) => _commitDraftConfig(),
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
                            !draft.hasActiveBlur
                                ? 'Sin desenfoque'
                                : '${draft.blurSigma.toStringAsFixed(1)} px',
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
                          value: draft.blurSigma
                              .clamp(0.0, WallpaperConfig.maxBlurSigma),
                          min: 0.0,
                          max: WallpaperConfig.maxBlurSigma,
                          divisions: 24,
                          onChangeStart: (_) => _isDraggingSlider.value = true,
                          onChanged: (v) {
                            final snapped =
                                v < WallpaperConfig.minActiveBlurSigma
                                    ? 0.0
                                    : v;
                            _draftNotifier.value =
                                draft.copyWith(blurSigma: snapped);
                          },
                          onChangeEnd: (_) => _commitDraftConfig(),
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
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}
