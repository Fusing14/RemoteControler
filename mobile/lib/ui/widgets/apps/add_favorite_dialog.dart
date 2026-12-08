import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../services/favorite_apps_service.dart';
import '../../utils/app_motion.dart';

/// Diálogo seguro para abrir una URL en el navegador predeterminado del PC.
Future<void> showOpenUrlDialog(
  BuildContext context, {
  required Future<void> Function(String validatedUrl) onOpenUrl,
}) {
  final urlController = TextEditingController();
  String? urlError;

  Widget buildShortcutChip(String label, String url) {
    return InkWell(
      onTap: () => urlController.text = url,
      borderRadius: BorderRadius.circular(6),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: const Color(0xFF0F1117),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: const Color(0xFF1E2230)),
        ),
        child: Text(
          label,
          style: const TextStyle(
              color: Color(0xFFCBD5E1),
              fontSize: 11,
              fontWeight: FontWeight.w600),
        ),
      ),
    );
  }

  return showSmoothDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (dialogCtx, setDialogState) {
        return AlertDialog(
          backgroundColor: const Color(0xFF161A23),
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: const Row(
            children: [
              Icon(Icons.open_in_browser_rounded,
                  color: Color(0xFF0EA5E9), size: 26),
              SizedBox(width: 10),
              Text(
                'Abrir URL en el PC',
                style: TextStyle(
                    color: Colors.white,
                    fontSize: 18,
                    fontWeight: FontWeight.bold),
              ),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Escribe o pega un enlace para abrirlo directamente en el navegador del PC:',
                style: TextStyle(color: Color(0xFF94A3B8), fontSize: 13),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: urlController,
                keyboardType: TextInputType.url,
                style: const TextStyle(color: Colors.white, fontSize: 14),
                decoration: InputDecoration(
                  hintText: 'https://ejemplo.com',
                  hintStyle:
                      const TextStyle(color: Colors.white30, fontSize: 14),
                  filled: true,
                  fillColor: const Color(0xFF0F1117),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: BorderSide.none,
                  ),
                  suffixIcon: IconButton(
                    icon: const Icon(Icons.paste_rounded,
                        color: Color(0xFF0EA5E9), size: 20),
                    tooltip: 'Pegar del portapapeles',
                    onPressed: () async {
                      final clip =
                          await Clipboard.getData(Clipboard.kTextPlain);
                      if (clip?.text != null && clip!.text!.isNotEmpty) {
                        urlController.text = clip.text!.trim();
                      }
                    },
                  ),
                ),
              ),
              if (urlError != null) ...[
                const SizedBox(height: 8),
                Text(
                  urlError!,
                  style:
                      const TextStyle(color: Color(0xFFEF4444), fontSize: 12),
                ),
              ],
              const SizedBox(height: 12),
              const Text(
                'Accesos rápidos:',
                style: TextStyle(
                    color: Color(0xFF64748B),
                    fontSize: 11,
                    fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  buildShortcutChip('YouTube', 'https://youtube.com'),
                  buildShortcutChip('GitHub', 'https://github.com'),
                  buildShortcutChip('Twitch', 'https://twitch.tv'),
                  buildShortcutChip('Google', 'https://google.com'),
                  buildShortcutChip('ChatGPT', 'https://chatgpt.com'),
                ],
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancelar',
                  style: TextStyle(color: Colors.white54)),
            ),
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF0EA5E9),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8)),
              ),
              icon: const Icon(Icons.launch_rounded,
                  size: 18, color: Colors.white),
              label: const Text('Abrir en PC',
                  style: TextStyle(
                      color: Colors.white, fontWeight: FontWeight.bold)),
              onPressed: () async {
                final raw = urlController.text.trim();
                if (raw.isEmpty) {
                  setDialogState(() => urlError = 'Introduce una URL válida.');
                  return;
                }
                String validatedUrl;
                try {
                  validatedUrl = FavoriteApp.normalizeAndValidateWebUrl(raw);
                } catch (e) {
                  setDialogState(() => urlError =
                      e.toString().replaceAll('Invalid argument(s): ', ''));
                  return;
                }
                Navigator.pop(ctx);
                await onOpenUrl(validatedUrl);
              },
            ),
          ],
        );
      },
    ),
  ).whenComplete(urlController.dispose);
}

/// Modal inferior para fijar una aplicación instalada del PC o una página web en Acceso Rápido.
Future<void> showAddFavoriteModal(
  BuildContext context, {
  required List<Map<String, dynamic>> apps,
  required bool isLoadingApps,
  required bool Function(Map<String, dynamic>) isAppPinned,
  required Future<void> Function(Map<String, dynamic>) onTogglePinApp,
  required Future<void> Function(String name, String rawUrl) onAddWeb,
}) async {
  String pickerSearch = '';
  final webNameCtrl = TextEditingController();
  final webUrlCtrl = TextEditingController();
  String? webError;

  Widget buildWebPresetChip(String label, String domain) {
    return ActionChip(
      backgroundColor: const Color(0xFF161A23),
      side: const BorderSide(color: Color(0xFF1E2230)),
      avatar: const Icon(Icons.public_rounded,
          size: 14, color: Color(0xFF0EA5E9)),
      label: Text(label,
          style: const TextStyle(color: Colors.white, fontSize: 12)),
      onPressed: () {
        webNameCtrl.text = label;
        webUrlCtrl.text = domain;
      },
    );
  }

  try {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF11141C),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetCtx) {
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            final filteredChoices = apps.where((app) {
              if (pickerSearch.isEmpty) return true;
              final n = (app['name'] as String? ?? '').toLowerCase();
              return n.contains(pickerSearch.toLowerCase());
            }).toList();

            return DefaultTabController(
              length: 2,
              child: SafeArea(
                child: Padding(
                  padding: EdgeInsets.only(
                    bottom: MediaQuery.of(ctx).viewInsets.bottom,
                  ),
                  child: SizedBox(
                    height: MediaQuery.of(ctx).size.height * 0.78,
                    child: Column(
                      children: [
                        const SizedBox(height: 8),
                        Container(
                          width: 40,
                          height: 4,
                          decoration: BoxDecoration(
                            color: Colors.white24,
                            borderRadius: BorderRadius.circular(2),
                          ),
                        ),
                        const SizedBox(height: 10),
                        const Padding(
                          padding: EdgeInsets.symmetric(horizontal: 16),
                          child: Row(
                            children: [
                              Icon(Icons.star_rounded,
                                  color: Color(0xFFF59E0B), size: 22),
                              SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  'Añadir a Acceso Rápido',
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontSize: 16,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 6),
                        const TabBar(
                          indicatorColor: Color(0xFFF59E0B),
                          labelColor: Colors.white,
                          unselectedLabelColor: Color(0xFF94A3B8),
                          tabs: [
                            Tab(
                              icon: Icon(Icons.apps_rounded, size: 18),
                              text: 'Aplicación del PC',
                            ),
                            Tab(
                              icon: Icon(Icons.public_rounded, size: 18),
                              text: 'Página Web',
                            ),
                          ],
                        ),
                        Expanded(
                          child: TabBarView(
                            children: [
                              // Pestaña 1: Elegir app instalada del PC
                              Column(
                                children: [
                                  Padding(
                                    padding: const EdgeInsets.all(12),
                                    child: TextField(
                                      onChanged: (v) => setSheetState(
                                          () => pickerSearch = v.trim()),
                                      style: const TextStyle(
                                          color: Colors.white, fontSize: 14),
                                      decoration: InputDecoration(
                                        hintText:
                                            'Buscar app (Spotify, Chrome, Discord...)',
                                        hintStyle: const TextStyle(
                                            color: Colors.white38),
                                        prefixIcon: const Icon(Icons.search,
                                            color: Colors.white54, size: 20),
                                        filled: true,
                                        fillColor: const Color(0xFF161A23),
                                        isDense: true,
                                        border: OutlineInputBorder(
                                          borderRadius:
                                              BorderRadius.circular(10),
                                          borderSide: BorderSide.none,
                                        ),
                                      ),
                                    ),
                                  ),
                                  Expanded(
                                    child: isLoadingApps
                                        ? const Center(
                                            child: CircularProgressIndicator(
                                                color: Color(0xFFF59E0B)),
                                          )
                                        : filteredChoices.isEmpty
                                            ? const Center(
                                                child: Text(
                                                  'No se encontraron apps en el PC.',
                                                  style: TextStyle(
                                                      color: Colors.white54),
                                                ),
                                              )
                                            : ListView.separated(
                                                padding:
                                                    const EdgeInsets.fromLTRB(
                                                        12, 0, 12, 16),
                                                itemCount:
                                                    filteredChoices.length,
                                                separatorBuilder: (_, __) =>
                                                    const SizedBox(height: 8),
                                                itemBuilder: (_, idx) {
                                                  final app =
                                                      filteredChoices[idx];
                                                  final pinned =
                                                      isAppPinned(app);
                                                  return Container(
                                                    decoration: BoxDecoration(
                                                      color: const Color(
                                                          0xFF161A23),
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                              10),
                                                      border: Border.all(
                                                        color: pinned
                                                            ? const Color(
                                                                    0xFFF59E0B)
                                                                .withOpacity(
                                                                    0.55)
                                                            : const Color(
                                                                0xFF1E2230),
                                                      ),
                                                    ),
                                                    child: ListTile(
                                                      dense: true,
                                                      title: Text(
                                                        app['name']
                                                                as String? ??
                                                            'App',
                                                        maxLines: 1,
                                                        overflow: TextOverflow
                                                            .ellipsis,
                                                        style: const TextStyle(
                                                          color: Colors.white,
                                                          fontWeight:
                                                              FontWeight.w600,
                                                        ),
                                                      ),
                                                      trailing: IconButton(
                                                        icon: Icon(
                                                          pinned
                                                              ? Icons
                                                                  .star_rounded
                                                              : Icons
                                                                  .add_circle_outline_rounded,
                                                          color: pinned
                                                              ? const Color(
                                                                  0xFFF59E0B)
                                                              : const Color(
                                                                  0xFF6366F1),
                                                        ),
                                                        onPressed: () async {
                                                          await onTogglePinApp(
                                                              app);
                                                          setSheetState(() {});
                                                        },
                                                      ),
                                                      onTap: () async {
                                                        await onTogglePinApp(
                                                            app);
                                                        setSheetState(() {});
                                                      },
                                                    ),
                                                  );
                                                },
                                              ),
                                  ),
                                ],
                              ),

                              // Pestaña 2: Añadir Página Web
                              SingleChildScrollView(
                                padding: const EdgeInsets.all(16),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    const Text(
                                      'Fija cualquier página web para abrirla directamente en el navegador del PC con un solo toque:',
                                      style: TextStyle(
                                          color: Color(0xFF94A3B8),
                                          fontSize: 12.5),
                                    ),
                                    const SizedBox(height: 12),
                                    Wrap(
                                      spacing: 6,
                                      runSpacing: 6,
                                      children: [
                                        buildWebPresetChip(
                                            'YouTube', 'youtube.com'),
                                        buildWebPresetChip(
                                            'Twitch', 'twitch.tv'),
                                        buildWebPresetChip(
                                            'ChatGPT', 'chatgpt.com'),
                                        buildWebPresetChip(
                                            'GitHub', 'github.com'),
                                        buildWebPresetChip(
                                            'Gmail', 'mail.google.com'),
                                      ],
                                    ),
                                    const SizedBox(height: 14),
                                    TextField(
                                      controller: webNameCtrl,
                                      style: const TextStyle(
                                          color: Colors.white, fontSize: 14),
                                      decoration: InputDecoration(
                                        labelText:
                                            'Nombre del acceso directo *',
                                        labelStyle: const TextStyle(
                                            color: Color(0xFF94A3B8)),
                                        hintText: 'Ej: YouTube, Mi Correo...',
                                        hintStyle: const TextStyle(
                                            color: Colors.white24),
                                        filled: true,
                                        fillColor: const Color(0xFF161A23),
                                        border: OutlineInputBorder(
                                          borderRadius:
                                              BorderRadius.circular(10),
                                          borderSide: BorderSide.none,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(height: 12),
                                    TextField(
                                      controller: webUrlCtrl,
                                      keyboardType: TextInputType.url,
                                      style: const TextStyle(
                                          color: Colors.white, fontSize: 14),
                                      decoration: InputDecoration(
                                        labelText: 'Dirección Web (URL) *',
                                        labelStyle: const TextStyle(
                                            color: Color(0xFF94A3B8)),
                                        hintText: 'youtube.com o https://...',
                                        hintStyle: const TextStyle(
                                            color: Colors.white24),
                                        prefixIcon: const Icon(
                                            Icons.public_rounded,
                                            color: Color(0xFF0EA5E9),
                                            size: 20),
                                        filled: true,
                                        fillColor: const Color(0xFF161A23),
                                        border: OutlineInputBorder(
                                          borderRadius:
                                              BorderRadius.circular(10),
                                          borderSide: BorderSide.none,
                                        ),
                                      ),
                                    ),
                                    if (webError != null) ...[
                                      const SizedBox(height: 10),
                                      Text(
                                        webError!,
                                        style: const TextStyle(
                                            color: Color(0xFFEF4444),
                                            fontSize: 12),
                                      ),
                                    ],
                                    const SizedBox(height: 16),
                                    SizedBox(
                                      width: double.infinity,
                                      height: 48,
                                      child: ElevatedButton.icon(
                                        style: ElevatedButton.styleFrom(
                                          backgroundColor:
                                              const Color(0xFF0EA5E9),
                                          shape: RoundedRectangleBorder(
                                            borderRadius:
                                                BorderRadius.circular(12),
                                          ),
                                        ),
                                        icon: const Icon(Icons.public_rounded,
                                            color: Colors.white, size: 18),
                                        label: const Text(
                                          'Guardar Página Web en Acceso Rápido',
                                          style: TextStyle(
                                            color: Colors.white,
                                            fontWeight: FontWeight.bold,
                                          ),
                                        ),
                                        onPressed: () async {
                                          final rawUrl = webUrlCtrl.text.trim();
                                          var name = webNameCtrl.text.trim();
                                          if (rawUrl.isEmpty) {
                                            setSheetState(() => webError =
                                                'Introduce la dirección web.');
                                            return;
                                          }
                                          if (name.isEmpty) {
                                            name = rawUrl
                                                .replaceFirst(
                                                    RegExp(r'^https?://'), '')
                                                .split('/')
                                                .first;
                                          }
                                          try {
                                            await onAddWeb(name, rawUrl);
                                            if (sheetCtx.mounted) {
                                              Navigator.pop(sheetCtx);
                                            }
                                          } catch (e) {
                                            setSheetState(() => webError = e
                                                .toString()
                                                .replaceAll(
                                                    'Invalid argument(s): ',
                                                    ''));
                                          }
                                        },
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  } finally {
    webNameCtrl.dispose();
    webUrlCtrl.dispose();
  }
}
