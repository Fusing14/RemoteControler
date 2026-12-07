import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../crypto/key_manager.dart';
import '../../services/favorite_apps_service.dart';
import '../../transport/control_client.dart';
import '../utils/app_motion.dart';
import '../widgets/app_background.dart';
import '../widgets/brand_icon.dart';

/// Pantalla para listar y gestionar aplicaciones y webs en el PC:
/// Pestaña 1: Instaladas (PRIMER APARTADO: "Mis Aplicaciones • Acceso Rápido" con Apps Win32/UWP y Páginas Web + catálogo completo).
/// Pestaña 2: Abiertas (Task Manager para ver ventanas activas y cerrar/forzar cierre).
/// En orientación horizontal (Landscape), integra las pestañas en una sola fila compacta superior
/// para dejar prácticamente el 100% de la pantalla útil.
class AppsScreen extends StatefulWidget {
  final RemoteControlClient controlClient;
  final SecureStorageAdapter? storage;
  final String hostId;
  final int initialTabIndex;

  const AppsScreen({
    super.key,
    required this.controlClient,
    this.storage,
    this.hostId = 'default_host',
    this.initialTabIndex = 0,
  });

  @override
  State<AppsScreen> createState() => _AppsScreenState();
}

class _AppsScreenState extends State<AppsScreen> {
  late final FavoriteAppsService _favoritesService = FavoriteAppsService(
    storage: widget.storage ?? MemorySecureStorageAdapter(),
  );

  // Estado Apartado 1: Mis Aplicaciones / Acceso Rápido (Apps + Webs) + Drag&Drop / Selección
  List<FavoriteApp> _favoriteApps = [];
  bool _isLoadingFavorites = true;
  final Set<String> _selectedFavoriteKeys = {};
  bool _selectionModeActive = false;
  int? _draggingFavoriteIndex;
  int? _hoverTargetFavoriteIndex;

  bool get _isSelectionMode =>
      _selectionModeActive || _selectedFavoriteKeys.isNotEmpty;

  // Estado Pestaña 1: Instaladas
  List<Map<String, dynamic>> _apps = [];
  bool _isLoadingApps = true;
  String? _appsErrorMessage;
  String _searchQuery = '';
  String? _launchingKey;

  // Estado Pestaña 2: Abiertas en ejecución
  List<Map<String, dynamic>> _runningApps = [];
  bool _isLoadingRunning = true;
  String? _runningErrorMessage;
  String _runningSearchQuery = '';
  int? _closingPid;
  bool _showBackgroundProcesses = false;

  // Estado Pestaña 3: Juegos instalados (Steam y Epic Games)
  List<Map<String, dynamic>> _games = [];
  bool _isLoadingGames = true;
  String? _gamesErrorMessage;
  String _gamesSearchQuery = '';
  String _gamesPlatformFilter = 'ALL';
  String? _launchingGameId;

  @override
  void initState() {
    super.initState();
    _loadFavoriteApps();
    _loadInstalledApps();
    _loadRunningApps();
    _loadGames();
  }

  Future<void> _loadFavoriteApps() async {
    setState(() => _isLoadingFavorites = true);
    try {
      final list = await _favoritesService.getFavorites(widget.hostId);
      if (mounted) {
        setState(() {
          _favoriteApps = list;
          _isLoadingFavorites = false;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() => _isLoadingFavorites = false);
      }
    }
  }

  bool _isAppPinned(Map<String, dynamic> app) {
    final appId = (app['app_id'] as String? ?? '').trim().toLowerCase();
    final targetPath =
        (app['target_path'] as String? ?? '').trim().toLowerCase();
    final name = (app['name'] as String? ?? '').trim().toLowerCase();
    return _favoriteApps.any((fav) {
      if (fav.isWeb) return false;
      if (appId.isNotEmpty && fav.appId.trim().toLowerCase() == appId) {
        return true;
      }
      if (targetPath.isNotEmpty &&
          fav.targetPath.trim().toLowerCase() == targetPath) {
        return true;
      }
      if (name.isNotEmpty && fav.name.trim().toLowerCase() == name) {
        return true;
      }
      return false;
    });
  }

  Future<void> _togglePinInstalledApp(Map<String, dynamic> app) async {
    final fav = FavoriteApp(
      type: 'app',
      appId: (app['app_id'] as String? ?? '').trim(),
      name: (app['name'] as String? ?? 'Aplicación').trim(),
      targetPath: (app['target_path'] as String? ?? '').trim(),
      platform: 'SYSTEM',
    );
    final wasPinned = _isAppPinned(app);
    try {
      final updated =
          await _favoritesService.toggleFavorite(widget.hostId, fav);
      HapticFeedback.selectionClick();
      if (mounted) {
        setState(() => _favoriteApps = updated);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: wasPinned
                ? const Color(0xFF334155)
                : const Color(0xFF6366F1),
            content: Text(
              wasPinned
                  ? '"${fav.name}" eliminada de Mis Aplicaciones'
                  : '"${fav.name}" añadida a Acceso Rápido',
              style: const TextStyle(
                  color: Colors.white, fontWeight: FontWeight.w600),
            ),
            duration: const Duration(seconds: 2),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: const Color(0xFFEF4444),
            content: Text(
              e.toString().replaceAll('Invalid argument(s): ', ''),
              style: const TextStyle(color: Colors.white),
            ),
          ),
        );
      }
    }
  }

  void _toggleFavoriteSelection(FavoriteApp fav) {
    HapticFeedback.selectionClick();
    setState(() {
      _selectionModeActive = true;
      if (_selectedFavoriteKeys.contains(fav.uniqueKey)) {
        _selectedFavoriteKeys.remove(fav.uniqueKey);
      } else {
        _selectedFavoriteKeys.add(fav.uniqueKey);
      }
    });
  }

  void _toggleSelectionModeHeader() {
    HapticFeedback.selectionClick();
    setState(() {
      if (_isSelectionMode) {
        _selectionModeActive = false;
        _selectedFavoriteKeys.clear();
      } else {
        _selectionModeActive = true;
      }
    });
  }

  void _cancelSelectionMode() {
    if (_isSelectionMode) {
      setState(() {
        _selectionModeActive = false;
        _selectedFavoriteKeys.clear();
      });
    }
  }

  Future<void> _reorderFavorite(int oldIndex, int newIndex) async {
    if (oldIndex == newIndex ||
        oldIndex < 0 ||
        oldIndex >= _favoriteApps.length ||
        newIndex < 0 ||
        newIndex >= _favoriteApps.length) {
      return;
    }
    HapticFeedback.selectionClick();
    final optimistic = List<FavoriteApp>.from(_favoriteApps);
    final moved = optimistic.removeAt(oldIndex);
    optimistic.insert(newIndex, moved);
    setState(() {
      _favoriteApps = optimistic;
    });
    try {
      final saved = await _favoritesService.reorderFavorites(
        widget.hostId,
        oldIndex,
        newIndex,
      );
      if (mounted) {
        setState(() => _favoriteApps = saved);
      }
    } catch (_) {
      await _loadFavoriteApps();
    }
  }

  Future<void> _removeFavoriteByIndex(int index) async {
    if (index < 0 || index >= _favoriteApps.length) return;
    final fav = _favoriteApps[index];
    final updated = await _favoritesService.removeFavorite(
      widget.hostId,
      appId: fav.appId,
      name: fav.name,
      targetPath: fav.targetPath,
      url: fav.url,
    );
    HapticFeedback.mediumImpact();
    if (mounted) {
      setState(() {
        _favoriteApps = updated;
        _selectedFavoriteKeys.remove(fav.uniqueKey);
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: const Color(0xFF334155),
          content: Text(
            '"${fav.name}" eliminada de Acceso Rápido.',
            style: const TextStyle(color: Colors.white),
          ),
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  Future<void> _deleteSelectedFavorites() async {
    if (_selectedFavoriteKeys.isEmpty) {
      _cancelSelectionMode();
      return;
    }
    final toRemove = _favoriteApps
        .where((f) => _selectedFavoriteKeys.contains(f.uniqueKey))
        .toList();

    List<FavoriteApp> updated = _favoriteApps;
    for (final fav in toRemove) {
      updated = await _favoritesService.removeFavorite(
        widget.hostId,
        appId: fav.appId,
        name: fav.name,
        targetPath: fav.targetPath,
        url: fav.url,
      );
    }

    HapticFeedback.lightImpact();
    if (mounted) {
      setState(() {
        _favoriteApps = updated;
        _selectedFavoriteKeys.clear();
        _selectionModeActive = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: const Color(0xFF334155),
          content: Text(
            toRemove.length == 1
                ? '"${toRemove.first.name}" eliminada de Acceso Rápido.'
                : '${toRemove.length} accesos eliminados de Acceso Rápido.',
            style: const TextStyle(color: Colors.white),
          ),
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  void _showOpenUrlDialog() {
    final urlController = TextEditingController();
    String? urlError;

    showDialog<void>(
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
                    style: const TextStyle(
                        color: Color(0xFFEF4444), fontSize: 12),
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
                    _buildUrlShortcutChip(
                        'YouTube', 'https://youtube.com', urlController),
                    _buildUrlShortcutChip(
                        'GitHub', 'https://github.com', urlController),
                    _buildUrlShortcutChip(
                        'Twitch', 'https://twitch.tv', urlController),
                    _buildUrlShortcutChip(
                        'Google', 'https://google.com', urlController),
                    _buildUrlShortcutChip(
                        'ChatGPT', 'https://chatgpt.com', urlController),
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
                    setDialogState(
                        () => urlError = 'Introduce una URL válida.');
                    return;
                  }
                  String validatedUrl;
                  try {
                    validatedUrl =
                        FavoriteApp.normalizeAndValidateWebUrl(raw);
                  } catch (e) {
                    setDialogState(() => urlError = e
                        .toString()
                        .replaceAll('Invalid argument(s): ', ''));
                    return;
                  }
                  Navigator.pop(ctx);
                  await _openUrlOnPc(validatedUrl);
                },
              ),
            ],
          );
        },
      ),
    ).whenComplete(urlController.dispose);
  }

  Widget _buildUrlShortcutChip(
      String label, String url, TextEditingController controller) {
    return InkWell(
      onTap: () => controller.text = url,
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

  Future<void> _openUrlOnPc(String validatedUrl) async {
    try {
      final res = await widget.controlClient.openUrl(validatedUrl);
      final status = res['status'] as String?;
      if (mounted) {
        if (status == 'SUCCESS') {
          HapticFeedback.lightImpact();
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              backgroundColor: const Color(0xFF0EA5E9),
              content: Text(
                'Abriendo $validatedUrl en el navegador del PC...',
                style: const TextStyle(
                    color: Colors.white, fontWeight: FontWeight.bold),
              ),
              duration: const Duration(seconds: 2),
            ),
          );
        } else {
          throw Exception(
              res['message'] ?? 'No se pudo abrir la URL en el PC.');
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: const Color(0xFFEF4444),
            content: Text(
              'Error al abrir URL: ${e.toString().replaceAll('Exception: ', '')}',
              style: const TextStyle(
                  color: Colors.white, fontWeight: FontWeight.w600),
            ),
            duration: const Duration(seconds: 3),
          ),
        );
      }
    }
  }

  Future<void> _showAddFavoriteModal() async {
    String pickerSearch = '';
    final webNameCtrl = TextEditingController();
    final webUrlCtrl = TextEditingController();
    String? webError;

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
            final filteredChoices = _apps.where((app) {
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
                              // Pestaña 1: Elegir cualquier app del PC (incluyendo Spotify/UWP) con 1 toque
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
                                    child: _isLoadingApps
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
                                                      _isAppPinned(app);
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
                                                          await _togglePinInstalledApp(
                                                              app);
                                                          setSheetState(() {});
                                                        },
                                                      ),
                                                      onTap: () async {
                                                        await _togglePinInstalledApp(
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

                              // Pestaña 2: Añadir Página Web (autocompleta https://, validación Zero-Trust)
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
                                        _webPresetChip('YouTube', 'youtube.com',
                                            webNameCtrl, webUrlCtrl),
                                        _webPresetChip('Twitch', 'twitch.tv',
                                            webNameCtrl, webUrlCtrl),
                                        _webPresetChip('ChatGPT', 'chatgpt.com',
                                            webNameCtrl, webUrlCtrl),
                                        _webPresetChip('GitHub', 'github.com',
                                            webNameCtrl, webUrlCtrl),
                                        _webPresetChip('Gmail',
                                            'mail.google.com', webNameCtrl, webUrlCtrl),
                                      ],
                                    ),
                                    const SizedBox(height: 14),
                                    TextField(
                                      controller: webNameCtrl,
                                      style: const TextStyle(
                                          color: Colors.white, fontSize: 14),
                                      decoration: InputDecoration(
                                        labelText: 'Nombre del acceso directo *',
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
                                            final updated =
                                                await _favoritesService
                                                    .addFavoriteWeb(
                                              widget.hostId,
                                              name: name,
                                              url: rawUrl,
                                            );
                                            if (mounted) {
                                              setState(() =>
                                                  _favoriteApps = updated);
                                            }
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

  Widget _webPresetChip(
    String label,
    String domain,
    TextEditingController nameCtrl,
    TextEditingController urlCtrl,
  ) {
    return ActionChip(
      backgroundColor: const Color(0xFF161A23),
      side: const BorderSide(color: Color(0xFF1E2230)),
      avatar: const Icon(Icons.public_rounded,
          size: 14, color: Color(0xFF0EA5E9)),
      label: Text(label,
          style: const TextStyle(color: Colors.white, fontSize: 12)),
      onPressed: () {
        nameCtrl.text = label;
        urlCtrl.text = domain;
      },
    );
  }

  Future<void> _loadInstalledApps() async {
    setState(() {
      _isLoadingApps = true;
      _appsErrorMessage = null;
    });

    try {
      final res = await widget.controlClient.sendCommand(
        commandId: 'APPS_LIST',
        payload: {},
        timeout: const Duration(seconds: 12),
      );

      final status = res['status'] as String?;
      if (status == 'SUCCESS') {
        final data = res['data'] as Map<String, dynamic>?;
        final list = (data?['apps'] as List<dynamic>? ?? [])
            .whereType<Map<String, dynamic>>()
            .toList();

        if (mounted) {
          setState(() {
            _apps = list;
            _isLoadingApps = false;
          });
        }
      } else {
        if (mounted) {
          setState(() {
            _appsErrorMessage = res['message'] as String? ??
                'No se pudieron listar las aplicaciones.';
            _isLoadingApps = false;
          });
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _appsErrorMessage = e
              .toString()
              .replaceAll('NetworkConnectionException: ', '')
              .replaceAll('Exception: ', '');
          _isLoadingApps = false;
        });
      }
    }
  }

  Future<void> _loadRunningApps() async {
    setState(() {
      _isLoadingRunning = true;
      _runningErrorMessage = null;
    });

    try {
      final res = await widget.controlClient.sendCommand(
        commandId: 'RUNNING_APPS_LIST',
        payload: {},
        timeout: const Duration(seconds: 10),
      );

      final status = res['status'] as String?;
      if (status == 'SUCCESS') {
        final data = res['data'] as Map<String, dynamic>?;
        final list = (data?['apps'] as List<dynamic>? ?? [])
            .whereType<Map<String, dynamic>>()
            .toList();

        if (mounted) {
          setState(() {
            _runningApps = list;
            _isLoadingRunning = false;
          });
        }
      } else {
        if (mounted) {
          setState(() {
            _runningErrorMessage = res['message'] as String? ??
                'No se pudieron listar los procesos activos.';
            _isLoadingRunning = false;
          });
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _runningErrorMessage = e
              .toString()
              .replaceAll('NetworkConnectionException: ', '')
              .replaceAll('Exception: ', '');
          _isLoadingRunning = false;
        });
      }
    }
  }

  Future<void> _launchApp(Map<String, dynamic> app) async {
    final appId = (app['app_id'] as String? ?? '').trim();
    final appName = (app['name'] as String? ?? 'Aplicación').trim();
    final targetPath = (app['target_path'] as String? ?? '').trim();
    final launchKey = appId.isNotEmpty ? appId : appName;

    setState(() => _launchingKey = launchKey);

    try {
      final payload = <String, dynamic>{
        'platform': 'SYSTEM',
        if (appId.isNotEmpty) 'app_id': appId,
        if (targetPath.isNotEmpty) 'target_path': targetPath,
      };
      final res = await widget.controlClient.sendCommand(
        commandId: 'APP_LAUNCH',
        payload: payload,
      );

      final status = res['status'] as String?;
      if (mounted) {
        if (status == 'SUCCESS') {
          HapticFeedback.lightImpact();
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              backgroundColor: const Color(0xFF10B981),
              content: Text(
                'Abriendo $appName en el PC...',
                style: const TextStyle(
                    color: Colors.white, fontWeight: FontWeight.bold),
              ),
              duration: const Duration(seconds: 2),
            ),
          );
        } else {
          throw Exception(
              res['message'] ?? 'Fallo al iniciar la aplicación en el PC.');
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: const Color(0xFFEF4444),
            content: Text(
              'Error al abrir: ${e.toString().replaceAll('Exception: ', '')}',
              style: const TextStyle(
                  color: Colors.white, fontWeight: FontWeight.w600),
            ),
            duration: const Duration(seconds: 3),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _launchingKey = null);
      }
    }
  }

  Future<void> _launchFavoriteItem(FavoriteApp fav) async {
    final launchKey = fav.uniqueKey;
    setState(() => _launchingKey = launchKey);

    try {
      final res = await widget.controlClient.sendCommand(
        commandId: fav.commandId,
        payload: fav.toLaunchPayload(),
      );

      final status = res['status'] as String?;
      if (mounted) {
        if (status == 'SUCCESS') {
          HapticFeedback.lightImpact();
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              backgroundColor: fav.isWeb
                  ? const Color(0xFF0EA5E9)
                  : const Color(0xFF10B981),
              content: Text(
                fav.isWeb
                    ? 'Abriendo ${fav.name} en el navegador del PC...'
                    : 'Abriendo ${fav.name} en el PC...',
                style: const TextStyle(
                    color: Colors.white, fontWeight: FontWeight.bold),
              ),
              duration: const Duration(seconds: 2),
            ),
          );
        } else {
          throw Exception(res['message'] ?? 'Fallo al abrir en el PC.');
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: const Color(0xFFEF4444),
            content: Text(
              'Error al abrir: ${e.toString().replaceAll('Exception: ', '')}',
              style: const TextStyle(
                  color: Colors.white, fontWeight: FontWeight.w600),
            ),
            duration: const Duration(seconds: 3),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _launchingKey = null);
      }
    }
  }

  Future<void> _closeRunningApp(int pid, String appName,
      {required bool force}) async {
    if (force) {
      final confirm = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: const Color(0xFF161A23),
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: const Row(
            children: [
              Icon(Icons.warning_amber_rounded,
                  color: Color(0xFFEF4444), size: 26),
              SizedBox(width: 10),
              Flexible(
                child: Text('Forzar Cierre',
                    style: TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                        fontSize: 18)),
              ),
            ],
          ),
          content: Text(
            '¿Deseas forzar la finalización de "$appName" (PID $pid)? Los datos no guardados podrían perderse.',
            style: const TextStyle(color: Color(0xFFCBD5E1), fontSize: 13),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancelar',
                  style: TextStyle(color: Colors.white54)),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFFEF4444)),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Forzar',
                  style: TextStyle(
                      color: Colors.white, fontWeight: FontWeight.bold)),
            ),
          ],
        ),
      );
      if (confirm != true) return;
    }

    setState(() => _closingPid = pid);

    try {
      final res = await widget.controlClient.sendCommand(
        commandId: 'APP_CLOSE',
        payload: {
          'pid': pid,
          'force': force,
        },
        timeout: const Duration(seconds: 8),
      );

      final status = res['status'] as String?;
      if (mounted) {
        if (status == 'SUCCESS') {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              backgroundColor: const Color(0xFF10B981),
              content: Text(
                force
                    ? 'Proceso $appName terminado a la fuerza.'
                    : 'Cerrando $appName...',
                style: const TextStyle(
                    color: Colors.white, fontWeight: FontWeight.bold),
              ),
              duration: const Duration(seconds: 2),
            ),
          );
          await _loadRunningApps();
        } else {
          throw Exception(res['message'] ?? 'No se pudo cerrar la aplicación.');
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: const Color(0xFFEF4444),
            content: Text(
              'Error al cerrar: ${e.toString().replaceAll('Exception: ', '')}',
              style: const TextStyle(
                  color: Colors.white, fontWeight: FontWeight.w600),
            ),
            duration: const Duration(seconds: 3),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _closingPid = null);
      }
    }
  }

  Future<void> _loadGames() async {
    setState(() {
      _isLoadingGames = true;
      _gamesErrorMessage = null;
    });

    try {
      final res = await widget.controlClient.sendCommand(
        commandId: 'GAMES_LIST',
        payload: {},
        timeout: const Duration(seconds: 12),
      );

      final status = res['status'] as String?;
      if (status == 'SUCCESS') {
        final data = res['data'] as Map<String, dynamic>?;
        final list = (data?['games'] as List<dynamic>? ?? [])
            .whereType<Map<String, dynamic>>()
            .toList();
        if (mounted) {
          setState(() {
            _games = list;
            _isLoadingGames = false;
          });
        }
      } else if (mounted) {
        setState(() {
          _gamesErrorMessage = res['message'] as String? ??
              'No se pudieron listar los juegos.';
          _isLoadingGames = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _gamesErrorMessage = e
              .toString()
              .replaceAll('NetworkConnectionException: ', '')
              .replaceAll('Exception: ', '');
          _isLoadingGames = false;
        });
      }
    }
  }

  Future<void> _launchGame(Map<String, dynamic> game) async {
    final gameId = (game['game_id']?.toString() ?? '').trim();
    if (gameId.isEmpty) return;
    final platform = game['platform']?.toString().toLowerCase() ?? 'steam';
    final gameName = game['name']?.toString() ?? 'Juego';
    final cardId = game['id']?.toString() ?? gameId;

    setState(() => _launchingGameId = cardId);

    try {
      final res = await widget.controlClient.sendCommand(
        commandId: 'GAME_LAUNCH',
        payload: {
          'platform': platform,
          'game_id': gameId,
        },
      );

      final status = res['status'] as String?;
      if (mounted) {
        if (status == 'SUCCESS') {
          HapticFeedback.lightImpact();
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              backgroundColor: const Color(0xFF10B981),
              content: Text(
                'Lanzando $gameName en el PC...',
                style: const TextStyle(
                    color: Colors.white, fontWeight: FontWeight.bold),
              ),
              duration: const Duration(seconds: 2),
            ),
          );
        } else {
          throw Exception(
              res['message'] ?? 'Fallo al lanzar el juego en el PC.');
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: const Color(0xFFEF4444),
            content: Text(
              'Error al lanzar: ${e.toString().replaceAll('Exception: ', '')}',
              style: const TextStyle(
                  color: Colors.white, fontWeight: FontWeight.w600),
            ),
            duration: const Duration(seconds: 3),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _launchingGameId = null);
      }
    }
  }

  List<Map<String, dynamic>> get _filteredGames {
    return _games.where((game) {
      final name = (game['name'] as String? ?? '').toLowerCase();
      final plat = (game['platform'] as String? ?? '').toUpperCase();
      final matchesQuery = _gamesSearchQuery.isEmpty ||
          name.contains(_gamesSearchQuery.toLowerCase());
      final matchesPlatform =
          _gamesPlatformFilter == 'ALL' || plat == _gamesPlatformFilter;
      return matchesQuery && matchesPlatform;
    }).toList();
  }

  List<Map<String, dynamic>> get _filteredInstalledApps {
    if (_searchQuery.isEmpty) return _apps;
    final q = _searchQuery.toLowerCase();
    return _apps.where((app) {
      final name = (app['name'] as String? ?? '').toLowerCase();
      return name.contains(q);
    }).toList();
  }

  List<Map<String, dynamic>> get _filteredRunningApps {
    if (_runningSearchQuery.isEmpty) return _runningApps;
    final q = _runningSearchQuery.toLowerCase();
    return _runningApps.where((app) {
      final name = (app['name'] as String? ?? '').toLowerCase();
      final title = (app['title'] as String? ?? '').toLowerCase();
      return name.contains(q) || title.contains(q);
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    final safeInitialIndex = widget.initialTabIndex.clamp(0, 2);

    return LayoutBuilder(
      builder: (context, constraints) {
        final isLandscape = constraints.maxWidth > constraints.maxHeight;

        return DefaultTabController(
          length: 3,
          initialIndex: safeInitialIndex,
          child: AppBackground(
            child: Scaffold(
              backgroundColor: Colors.transparent,
              appBar: _isSelectionMode
                  ? AppBar(
                      backgroundColor: const Color(0xFF1B1F30),
                      elevation: 0,
                      toolbarHeight: isLandscape ? 44 : 56,
                      leading: IconButton(
                        icon: const Icon(Icons.close_rounded,
                            color: Colors.white),
                        tooltip: 'Cancelar selección',
                        onPressed: _cancelSelectionMode,
                      ),
                      title: Text(
                        _selectedFavoriteKeys.isEmpty
                            ? 'Selecciona accesos a eliminar'
                            : '${_selectedFavoriteKeys.length} seleccionada(s)',
                        style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.bold,
                          color: Colors.white,
                        ),
                      ),
                      actions: [
                        if (_selectedFavoriteKeys.isNotEmpty)
                          IconButton(
                            icon: const Icon(Icons.delete_outline_rounded,
                                color: Color(0xFFEF4444), size: 24),
                            tooltip: 'Eliminar seleccionadas',
                            onPressed: _deleteSelectedFavorites,
                          ),
                      ],
                    )
                  : isLandscape
                      // EN HORIZONTAL: Una única barra ultrafina (42px) integrando 3 pestañas + recarga
                      ? AppBar(
                          backgroundColor:
                              const Color(0xFF11141C).withOpacity(0.92),
                          elevation: 0,
                          toolbarHeight: 42,
                          titleSpacing: 0,
                          title: const TabBar(
                            indicatorColor: Color(0xFF6366F1),
                            indicatorWeight: 2.5,
                            labelColor: Colors.white,
                            unselectedLabelColor: Color(0xFF94A3B8),
                            labelStyle: TextStyle(
                                fontWeight: FontWeight.bold, fontSize: 12),
                            tabs: [
                              Tab(height: 38, text: 'Instaladas y Webs'),
                              Tab(height: 38, text: 'Abiertas (Procesos)'),
                              Tab(height: 38, text: 'Juegos instalados'),
                            ],
                          ),
                          actions: [
                            IconButton(
                              icon: const Icon(Icons.refresh,
                                  color: Colors.white70, size: 20),
                              tooltip: 'Recargar',
                              onPressed: () {
                                _loadInstalledApps();
                                _loadRunningApps();
                                _loadGames();
                              },
                            ),
                          ],
                        )
                      // EN VERTICAL: Barra estándar con 3 pestañas claras
                      : AppBar(
                          backgroundColor:
                              const Color(0xFF11141C).withOpacity(0.92),
                          elevation: 0,
                          title: const Text(
                            'Aplicaciones, Webs y Juegos',
                            style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.bold,
                                color: Colors.white),
                          ),
                          bottom: const TabBar(
                            indicatorColor: Color(0xFF6366F1),
                            indicatorWeight: 3,
                            labelColor: Colors.white,
                            unselectedLabelColor: Color(0xFF94A3B8),
                            labelStyle: TextStyle(
                                fontWeight: FontWeight.bold, fontSize: 11.5),
                            tabs: [
                              Tab(
                                icon: Icon(Icons.apps_rounded, size: 19),
                                text: 'Instaladas',
                              ),
                              Tab(
                                icon:
                                    Icon(Icons.view_carousel_rounded, size: 19),
                                text: 'Abiertas',
                              ),
                              Tab(
                                icon:
                                    Icon(Icons.sports_esports_rounded, size: 19),
                                text: 'Juegos instalados',
                              ),
                            ],
                          ),
                          actions: [
                            IconButton(
                              icon: const Icon(Icons.refresh,
                                  color: Colors.white70),
                              tooltip: 'Recargar aplicaciones, procesos y juegos',
                              onPressed: () {
                                _loadInstalledApps();
                                _loadRunningApps();
                                _loadGames();
                              },
                            ),
                          ],
                        ),
              body: SafeArea(
                child: TabBarView(
                  children: [
                    _buildInstalledTab(isLandscape: isLandscape),
                    _buildRunningTab(isLandscape: isLandscape),
                    _buildGamesTab(isLandscape: isLandscape),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildInstalledTab({required bool isLandscape}) {
    final filtered = _filteredInstalledApps;

    return LayoutBuilder(
      builder: (context, constraints) {
        final isWide = constraints.maxWidth >= 600;
        final favCrossAxisCount = constraints.maxWidth >= 820
            ? 6
            : (isWide ? 5 : (constraints.maxWidth < 360 ? 3 : 4));

        return CustomScrollView(
          slivers: [
            // =================================================================
            // PRIMER APARTADO: MIS APLICACIONES • ACCESO RÁPIDO (CUADRADAS + DRAG&DROP)
            // =================================================================
            SliverToBoxAdapter(
              child: Container(
                padding: EdgeInsets.fromLTRB(
                    14, isLandscape ? 8 : 12, 14, isLandscape ? 8 : 12),
                decoration: BoxDecoration(
                  color: const Color(0xFF0E111A).withOpacity(0.84),
                  border: const Border(
                    bottom: BorderSide(color: Color(0xFF1E2230)),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.star_rounded,
                            color: Color(0xFFF59E0B), size: 17),
                        const SizedBox(width: 6),
                        const Expanded(
                          child: Text(
                            'MIS APLICACIONES • ACCESO RÁPIDO',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: Color(0xFFF8FAFC),
                              fontSize: 11,
                              fontWeight: FontWeight.w800,
                              letterSpacing: 1.0,
                            ),
                          ),
                        ),
                        if (_favoriteApps.isNotEmpty) ...[
                          const SizedBox(width: 4),
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            icon: Icon(
                              _isSelectionMode
                                  ? Icons.close_rounded
                                  : Icons.checklist_rounded,
                              color: _isSelectionMode
                                  ? const Color(0xFFEF4444)
                                  : const Color(0xFF94A3B8),
                              size: 19,
                            ),
                            tooltip: _isSelectionMode
                                ? 'Salir de selección'
                                : 'Seleccionar para eliminar',
                            onPressed: _toggleSelectionModeHeader,
                          ),
                        ],
                        const SizedBox(width: 4),
                        TextButton.icon(
                          style: TextButton.styleFrom(
                            backgroundColor:
                                const Color(0xFFF59E0B).withOpacity(0.15),
                            foregroundColor: const Color(0xFFF59E0B),
                            padding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 6),
                            minimumSize: const Size(48, 36),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(8),
                            ),
                          ),
                          icon: const Icon(Icons.add_rounded, size: 16),
                          label: const Text(
                            'Añadir',
                            style: TextStyle(
                                fontSize: 12, fontWeight: FontWeight.bold),
                          ),
                          onPressed: _showAddFavoriteModal,
                        ),
                      ],
                    ),
                    // Zona de papelera visible solo mientras se arrastra una tarjeta
                    AnimatedSize(
                      duration: AppMotion.duration(context, AppMotion.micro),
                      curve: AppMotion.standardCurve,
                      child: _draggingFavoriteIndex != null
                          ? Padding(
                              padding: const EdgeInsets.only(top: 6, bottom: 2),
                              child: DragTarget<int>(
                                onWillAcceptWithDetails: (_) => true,
                                onAcceptWithDetails: (details) {
                                  final idx = details.data;
                                  setState(() {
                                    _draggingFavoriteIndex = null;
                                    _hoverTargetFavoriteIndex = null;
                                  });
                                  _removeFavoriteByIndex(idx);
                                },
                                builder: (ctx, candidateData, rejectedData) {
                                  final isHot = candidateData.isNotEmpty;
                                  return AnimatedContainer(
                                    duration: AppMotion.duration(
                                        context, AppMotion.micro),
                                    curve: AppMotion.standardCurve,
                                    width: double.infinity,
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 12, vertical: 9),
                                    decoration: BoxDecoration(
                                      color: isHot
                                          ? const Color(0xFFEF4444)
                                              .withOpacity(0.28)
                                          : const Color(0xFFEF4444)
                                              .withOpacity(0.12),
                                      borderRadius: BorderRadius.circular(10),
                                      border: Border.all(
                                        color: const Color(0xFFEF4444)
                                            .withOpacity(isHot ? 0.95 : 0.45),
                                        width: isHot ? 1.8 : 1.1,
                                      ),
                                    ),
                                    child: Row(
                                      mainAxisAlignment:
                                          MainAxisAlignment.center,
                                      children: [
                                        Icon(
                                          Icons.delete_outline_rounded,
                                          color: isHot
                                              ? Colors.white
                                              : const Color(0xFFFCA5A5),
                                          size: 18,
                                        ),
                                        const SizedBox(width: 6),
                                        Text(
                                          isHot
                                              ? 'Suelta para eliminar'
                                              : 'Arrastra aquí para eliminar • O suelta sobre otra tarjeta para reordenar',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            color: isHot
                                                ? Colors.white
                                                : const Color(0xFFFCA5A5),
                                            fontSize: 11.5,
                                            fontWeight: FontWeight.w700,
                                          ),
                                        ),
                                      ],
                                    ),
                                  );
                                },
                              ),
                            )
                          : const SizedBox.shrink(),
                    ),
                    const SizedBox(height: 8),
                    if (_isLoadingFavorites)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 10),
                        child: Center(
                          child: SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Color(0xFFF59E0B),
                            ),
                          ),
                        ),
                      )
                    else if (_favoriteApps.isEmpty)
                      InkWell(
                        borderRadius: BorderRadius.circular(12),
                        onTap: _showAddFavoriteModal,
                        child: Container(
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 10),
                          decoration: BoxDecoration(
                            color: const Color(0xFF161A23),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: const Color(0xFFF59E0B).withOpacity(0.3),
                            ),
                          ),
                          child: const Row(
                            children: [
                              Icon(Icons.bolt_rounded,
                                  color: Color(0xFFF59E0B), size: 20),
                              SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  'Fija tus apps (Spotify, Discord, Chrome...) o páginas web favoritas para abrirlas en 1 toque.',
                                  style: TextStyle(
                                      color: Color(0xFF94A3B8), fontSize: 12),
                                ),
                              ),
                            ],
                          ),
                        ),
                      )
                    else
                      GridView.builder(
                        shrinkWrap: true,
                        physics: const NeverScrollableScrollPhysics(),
                        itemCount: _favoriteApps.length,
                        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: favCrossAxisCount,
                          mainAxisSpacing: 8,
                          crossAxisSpacing: 8,
                          childAspectRatio: 1.0,
                        ),
                        itemBuilder: (_, idx) {
                          final fav = _favoriteApps[idx];
                          return _buildDraggableSquareFavoriteCard(
                            fav: fav,
                            index: idx,
                          );
                        },
                      ),
                  ],
                ),
              ),
            ),

            // =================================================================
            // BUSCADOR COMPACTO + ACCIÓN "ABRIR URL" JUSTO DEBAJO
            // =================================================================
            SliverToBoxAdapter(
              child: Container(
                padding: EdgeInsets.fromLTRB(
                    14, isLandscape ? 6 : 10, 14, isLandscape ? 6 : 10),
                color: const Color(0xFF0F1117).withOpacity(0.84),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    TextField(
                      onChanged: (val) =>
                          setState(() => _searchQuery = val.trim()),
                      style: const TextStyle(color: Colors.white, fontSize: 14),
                      decoration: InputDecoration(
                        hintText:
                            'Buscar en ${filtered.length} aplicaciones del PC...',
                        hintStyle: const TextStyle(
                            color: Colors.white38, fontSize: 13.5),
                        prefixIcon: const Icon(Icons.search,
                            color: Colors.white54, size: 20),
                        filled: true,
                        fillColor: const Color(0xFF161A23),
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(
                            vertical: 10, horizontal: 14),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: BorderSide.none,
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    SubtleTapScale(
                      onTap: _showOpenUrlDialog,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 9),
                        decoration: BoxDecoration(
                          color: const Color(0xFF0EA5E9).withOpacity(0.14),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: const Color(0xFF0EA5E9).withOpacity(0.4),
                          ),
                        ),
                        child: const Row(
                          children: [
                            Icon(Icons.open_in_browser_rounded,
                                color: Color(0xFF38BDF8), size: 19),
                            SizedBox(width: 9),
                            Expanded(
                              child: Text(
                                'Abrir URL en el navegador del PC',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                            Icon(Icons.arrow_forward_ios_rounded,
                                color: Color(0xFF38BDF8), size: 13),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),

            // =================================================================
            // LISTADO COMPLETO DE APLICACIONES ESCANEADAS (CON ESTRELLA/PIN)
            // =================================================================
            if (_isLoadingApps)
              const SliverFillRemaining(
                hasScrollBody: false,
                child: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      CircularProgressIndicator(color: Color(0xFF6366F1)),
                      SizedBox(height: 14),
                      Text('Explorando programas y apps Store en el PC...',
                          style: TextStyle(color: Colors.white70)),
                    ],
                  ),
                ),
              )
            else if (_appsErrorMessage != null)
              SliverFillRemaining(
                hasScrollBody: false,
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.error_outline,
                            size: 48, color: Color(0xFFEF4444)),
                        const SizedBox(height: 12),
                        Text(_appsErrorMessage!,
                            textAlign: TextAlign.center,
                            style: const TextStyle(color: Colors.white)),
                        const SizedBox(height: 16),
                        ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFF6366F1)),
                          icon: const Icon(Icons.refresh, color: Colors.white),
                          label: const Text('Reintentar',
                              style: TextStyle(color: Colors.white)),
                          onPressed: _loadInstalledApps,
                        ),
                      ],
                    ),
                  ),
                ),
              )
            else if (filtered.isEmpty)
              const SliverFillRemaining(
                hasScrollBody: false,
                child: Center(
                  child: Padding(
                    padding: EdgeInsets.all(24),
                    child: Text(
                      'No se encontraron aplicaciones.',
                      style: TextStyle(color: Colors.white54, fontSize: 14),
                    ),
                  ),
                ),
              )
            else
              SliverPadding(
                padding: EdgeInsets.all(isLandscape ? 10 : 14),
                sliver: isWide
                    ? SliverGrid(
                        gridDelegate:
                            const SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: 2,
                          mainAxisSpacing: 8,
                          crossAxisSpacing: 8,
                          mainAxisExtent: 72,
                        ),
                        delegate: SliverChildBuilderDelegate(
                          (ctx, index) =>
                              _buildInstalledAppTile(filtered[index]),
                          childCount: filtered.length,
                        ),
                      )
                    : SliverList(
                        delegate: SliverChildBuilderDelegate(
                          (ctx, index) => Padding(
                            padding: const EdgeInsets.only(bottom: 10),
                            child: _buildInstalledAppTile(filtered[index]),
                          ),
                          childCount: filtered.length,
                        ),
                      ),
              ),
          ],
        );
      },
    );
  }

  Widget _buildInstalledAppTile(Map<String, dynamic> app) {
    final appId = (app['app_id'] as String? ?? '').trim();
    final appName = (app['name'] as String? ?? 'Aplicación').trim();
    final launchKey = appId.isNotEmpty ? appId : appName;
    final isLaunching = _launchingKey == launchKey;
    final isPinned = _isAppPinned(app);
    final rawTarget = (app['target_path'] as String? ?? '').trim();
    final isStoreApp = rawTarget.toLowerCase().startsWith('shell:appsfolder\\');

    return AnimatedContainer(
      duration: AppMotion.duration(context, AppMotion.micro),
      curve: AppMotion.standardCurve,
      decoration: BoxDecoration(
        color: const Color(0xFF161A23),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: isPinned
              ? const Color(0xFFF59E0B).withOpacity(0.35)
              : const Color(0xFF1E2230),
        ),
      ),
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
        leading: BrandIcon(
          name: appName,
          targetPath: rawTarget,
          size: 38,
          borderRadius: 10,
        ),
        title: Text(
          appName,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
              color: Colors.white, fontWeight: FontWeight.bold, fontSize: 13.5),
        ),
        subtitle: Text(
          isStoreApp
              ? 'Microsoft Store / UWP'
              : (rawTarget.isNotEmpty
                  ? rawTarget
                  : 'Acceso directo de Windows'),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 10.5),
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              icon: SmoothStateSwitcher(
                duration: AppMotion.micro,
                child: Icon(
                  isPinned ? Icons.star_rounded : Icons.star_outline_rounded,
                  key: ValueKey(isPinned),
                  color: isPinned ? const Color(0xFFF59E0B) : Colors.white38,
                  size: 22,
                ),
              ),
              tooltip: isPinned
                  ? 'Quitar de Acceso Rápido'
                  : 'Añadir a Acceso Rápido',
              onPressed: () => _togglePinInstalledApp(app),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF6366F1),
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                minimumSize: const Size(56, 36),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8)),
              ),
              onPressed: isLaunching ? null : () => _launchApp(app),
              child: isLaunching
                  ? const SizedBox(
                      width: 15,
                      height: 15,
                      child: CircularProgressIndicator(
                          color: Colors.white, strokeWidth: 2),
                    )
                  : const Text(
                      'Abrir',
                      style: TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                          fontSize: 12),
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildRunningTab({required bool isLandscape}) {
    final filtered = _filteredRunningApps;
    final primaryApps =
        filtered.where((a) => a['category'] == 'primary').toList();
    final backgroundApps =
        filtered.where((a) => a['category'] == 'background').toList();

    return Column(
      children: [
        // En horizontal, una sola barra delgada con buscador + contador + toggle secundarios
        Container(
          padding: EdgeInsets.symmetric(
            horizontal: 14,
            vertical: isLandscape ? 6 : 10,
          ),
          color: const Color(0xFF0F1117),
          child: isLandscape
              ? Row(
                  children: [
                    Expanded(child: _buildRunningSearchField()),
                    const SizedBox(width: 8),
                    _buildPrimaryCountBadge(primaryApps.length),
                    const SizedBox(width: 8),
                    _buildBackgroundFilterChip(backgroundApps.length),
                  ],
                )
              : Column(
                  children: [
                    Row(
                      children: [
                        Expanded(child: _buildRunningSearchField()),
                        const SizedBox(width: 8),
                        IconButton(
                          style: IconButton.styleFrom(
                            backgroundColor: const Color(0xFF161A23),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10),
                            ),
                          ),
                          icon: const Icon(Icons.refresh_rounded,
                              color: Color(0xFF10B981), size: 20),
                          tooltip: 'Recargar procesos',
                          onPressed:
                              _isLoadingRunning ? null : _loadRunningApps,
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        alignment: WrapAlignment.spaceBetween,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          _buildPrimaryCountBadge(primaryApps.length),
                          _buildBackgroundFilterChip(backgroundApps.length),
                        ],
                      ),
                    ),
                  ],
                ),
        ),

        // Contenido principal
        Expanded(
          child: _isLoadingRunning
              ? const Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      CircularProgressIndicator(color: Color(0xFF10B981)),
                      SizedBox(height: 14),
                      Text('Consultando ventanas y tareas en el PC...',
                          style: TextStyle(color: Colors.white70)),
                    ],
                  ),
                )
              : _runningErrorMessage != null
                  ? Center(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.error_outline,
                                size: 48, color: Color(0xFFEF4444)),
                            const SizedBox(height: 12),
                            Text(_runningErrorMessage!,
                                textAlign: TextAlign.center,
                                style: const TextStyle(color: Colors.white)),
                            const SizedBox(height: 16),
                            ElevatedButton.icon(
                              style: ElevatedButton.styleFrom(
                                  backgroundColor: const Color(0xFF10B981)),
                              icon: const Icon(Icons.refresh,
                                  color: Colors.white),
                              label: const Text('Reintentar',
                                  style: TextStyle(color: Colors.white)),
                              onPressed: _loadRunningApps,
                            ),
                          ],
                        ),
                      ),
                    )
                  : primaryApps.isEmpty &&
                          (!_showBackgroundProcesses || backgroundApps.isEmpty)
                      ? Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Text(
                                'No hay aplicaciones activas en el escritorio.',
                                style: TextStyle(
                                    color: Colors.white54, fontSize: 14),
                              ),
                              const SizedBox(height: 12),
                              OutlinedButton.icon(
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: const Color(0xFF10B981),
                                  side: const BorderSide(
                                      color: Color(0xFF10B981)),
                                ),
                                icon: const Icon(Icons.refresh, size: 18),
                                label: const Text('Actualizar lista'),
                                onPressed: _loadRunningApps,
                              ),
                            ],
                          ),
                        )
                      : LayoutBuilder(
                          builder: (context, constraints) {
                            final isWide = constraints.maxWidth >= 640;
                            final cardWidth = isWide
                                ? (constraints.maxWidth - 38) / 2
                                : constraints.maxWidth - 28;

                            return ListView(
                              padding: EdgeInsets.all(isLandscape ? 10 : 14),
                              children: [
                                Row(
                                  children: [
                                    const Icon(Icons.desktop_windows_rounded,
                                        size: 16, color: Color(0xFF10B981)),
                                    const SizedBox(width: 8),
                                    Text(
                                      'VENTANAS PRINCIPALES (${primaryApps.length})',
                                      style: const TextStyle(
                                        color: Color(0xFF94A3B8),
                                        fontSize: 11,
                                        fontWeight: FontWeight.w800,
                                        letterSpacing: 1.1,
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 8),
                                if (primaryApps.isEmpty)
                                  Container(
                                    padding: const EdgeInsets.all(14),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFF161A23),
                                      borderRadius: BorderRadius.circular(10),
                                    ),
                                    child: const Text(
                                      'No hay ventanas principales abiertas en la barra de tareas.',
                                      style: TextStyle(
                                          color: Colors.white54, fontSize: 13),
                                    ),
                                  )
                                else if (isWide)
                                  Wrap(
                                    spacing: 10,
                                    runSpacing: 10,
                                    children: primaryApps
                                        .map(
                                          (app) => SizedBox(
                                            width: cardWidth,
                                            child: _buildProcessCard(app),
                                          ),
                                        )
                                        .toList(),
                                  )
                                else
                                  ...primaryApps.map((app) => Padding(
                                        padding:
                                            const EdgeInsets.only(bottom: 10),
                                        child: _buildProcessCard(app),
                                      )),
                                if (_showBackgroundProcesses) ...[
                                  const SizedBox(height: 16),
                                  Row(
                                    children: [
                                      const Icon(Icons.memory_rounded,
                                          size: 16, color: Color(0xFF6366F1)),
                                      const SizedBox(width: 8),
                                      Text(
                                        'PROCESOS SECUNDARIOS (${backgroundApps.length})',
                                        style: const TextStyle(
                                          color: Color(0xFF94A3B8),
                                          fontSize: 11,
                                          fontWeight: FontWeight.w800,
                                          letterSpacing: 1.1,
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 8),
                                  if (backgroundApps.isEmpty)
                                    Container(
                                      padding: const EdgeInsets.all(14),
                                      decoration: BoxDecoration(
                                        color: const Color(0xFF161A23),
                                        borderRadius: BorderRadius.circular(10),
                                      ),
                                      child: const Text(
                                        'No se detectaron procesos secundarios en la sesión.',
                                        style: TextStyle(
                                            color: Colors.white54,
                                            fontSize: 13),
                                      ),
                                    )
                                  else if (isWide)
                                    Wrap(
                                      spacing: 10,
                                      runSpacing: 10,
                                      children: backgroundApps
                                          .map(
                                            (app) => SizedBox(
                                              width: cardWidth,
                                              child: _buildProcessCard(app),
                                            ),
                                          )
                                          .toList(),
                                    )
                                  else
                                    ...backgroundApps.map((app) => Padding(
                                          padding:
                                              const EdgeInsets.only(bottom: 10),
                                          child: _buildProcessCard(app),
                                        )),
                                ],
                              ],
                            );
                          },
                        ),
        ),
      ],
    );
  }

  Widget _buildRunningSearchField() {
    return TextField(
      onChanged: (val) => setState(() => _runningSearchQuery = val.trim()),
      style: const TextStyle(color: Colors.white, fontSize: 14),
      decoration: InputDecoration(
        hintText: 'Buscar apps activas o ventanas...',
        hintStyle: const TextStyle(color: Colors.white38, fontSize: 13.5),
        prefixIcon: const Icon(Icons.search, color: Colors.white54, size: 20),
        filled: true,
        fillColor: const Color(0xFF161A23),
        isDense: true,
        contentPadding:
            const EdgeInsets.symmetric(vertical: 10, horizontal: 14),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide.none,
        ),
      ),
    );
  }

  Widget _buildPrimaryCountBadge(int count) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: const Color(0xFF10B981).withOpacity(0.15),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        'Activas: $count',
        style: const TextStyle(
          color: Color(0xFF10B981),
          fontSize: 12,
          fontWeight: FontWeight.bold,
        ),
      ),
    );
  }

  Widget _buildBackgroundFilterChip(int count) {
    return FilterChip(
      label: Text(
        '2º Plano ($count)',
        style: TextStyle(
          color: _showBackgroundProcesses
              ? Colors.white
              : const Color(0xFF94A3B8),
          fontSize: 12,
          fontWeight:
              _showBackgroundProcesses ? FontWeight.bold : FontWeight.normal,
        ),
      ),
      selected: _showBackgroundProcesses,
      onSelected: (val) => setState(() => _showBackgroundProcesses = val),
      backgroundColor: const Color(0xFF161A23),
      selectedColor: const Color(0xFF6366F1),
      checkmarkColor: Colors.white,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: BorderSide(
          color: _showBackgroundProcesses
              ? const Color(0xFF6366F1)
              : const Color(0xFF1E2230),
        ),
      ),
    );
  }

  Widget _buildProcessCard(Map<String, dynamic> app) {
    final pid = app['pid'] as int? ?? 0;
    final name = app['name'] as String? ?? 'Proceso';
    final title = app['title'] as String? ?? name;
    final memMb = (app['memory_mb'] as num?)?.toDouble() ?? 0.0;
    final isClosing = _closingPid == pid;
    final isBackground = app['category'] == 'background';
    final isForeground = app['is_foreground'] == true;

    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFF161A23),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: isForeground
              ? const Color(0xFF10B981).withOpacity(0.5)
              : const Color(0xFF1E2230),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: isBackground
                        ? const Color(0xFF6366F1).withOpacity(0.12)
                        : const Color(0xFF10B981).withOpacity(0.12),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Icon(
                    isBackground
                        ? Icons.memory_rounded
                        : Icons.desktop_windows_rounded,
                    color: isBackground
                        ? const Color(0xFF818CF8)
                        : const Color(0xFF10B981),
                    size: 20,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.bold,
                                  fontSize: 14),
                            ),
                          ),
                          if (isForeground) ...[
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 6, vertical: 2),
                              decoration: BoxDecoration(
                                color: const Color(0xFF10B981).withOpacity(0.2),
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: const Text(
                                'En pantalla',
                                style: TextStyle(
                                    color: Color(0xFF10B981),
                                    fontSize: 10,
                                    fontWeight: FontWeight.bold),
                              ),
                            ),
                          ] else if (isBackground) ...[
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 6, vertical: 2),
                              decoration: BoxDecoration(
                                color: const Color(0xFF6366F1).withOpacity(0.2),
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: const Text(
                                '2º Plano',
                                style: TextStyle(
                                    color: Color(0xFF818CF8),
                                    fontSize: 10,
                                    fontWeight: FontWeight.bold),
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        memMb > 0
                            ? '$name • PID $pid • ${memMb.toStringAsFixed(0)} MB'
                            : '$name • PID $pid',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            color: Color(0xFF94A3B8),
                            fontSize: 11,
                            fontWeight: FontWeight.w500),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: const Color(0xFFF59E0B),
                    side: const BorderSide(color: Color(0xFFF59E0B), width: 1),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8)),
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  ),
                  icon: isClosing
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: Color(0xFFF59E0B)),
                        )
                      : const Icon(Icons.close_rounded, size: 16),
                  label: const Text('Cerrar', style: TextStyle(fontSize: 12)),
                  onPressed: isClosing
                      ? null
                      : () => _closeRunningApp(pid, name, force: false),
                ),
                const SizedBox(width: 8),
                ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFFEF4444),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8)),
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  ),
                  icon: const Icon(Icons.dangerous_rounded,
                      size: 16, color: Colors.white),
                  label: const Text('Forzar',
                      style: TextStyle(
                          fontSize: 12,
                          color: Colors.white,
                          fontWeight: FontWeight.bold)),
                  onPressed: isClosing
                      ? null
                      : () => _closeRunningApp(pid, name, force: true),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// Tarjeta cuadrada (1:1) con icono centrado + nombre debajo y reordenación arrastrando.
  Widget _buildDraggableSquareFavoriteCard({
    required FavoriteApp fav,
    required int index,
  }) {
    final isLaunching = _launchingKey == fav.uniqueKey;
    final isSelected = _selectedFavoriteKeys.contains(fav.uniqueKey);
    final isHoverTarget = _hoverTargetFavoriteIndex == index;
    final meta = BrandCatalog.resolve(
      name: fav.name,
      targetPath: fav.targetPath,
      url: fav.url,
      isWeb: fav.isWeb,
    );
    final brandColor = Color(meta.primaryColorHex);

    Widget buildSquareBody({bool isDraggingFeedback = false}) {
      return AnimatedContainer(
        duration: AppMotion.duration(context, AppMotion.micro),
        curve: AppMotion.standardCurve,
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
        decoration: BoxDecoration(
          color: isSelected
              ? const Color(0xFF261C2E)
              : (isHoverTarget
                  ? brandColor.withOpacity(0.22)
                  : const Color(0xFF161A23).withOpacity(0.94)),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: isSelected
                ? const Color(0xFFEF4444)
                : (isHoverTarget
                    ? const Color(0xFFF59E0B)
                    : brandColor.withOpacity(isDraggingFeedback ? 0.85 : 0.36)),
            width: (isSelected || isHoverTarget || isDraggingFeedback)
                ? 2.0
                : 1.1,
          ),
          boxShadow: isDraggingFeedback
              ? [
                  BoxShadow(
                    color: Colors.black.withOpacity(0.45),
                    blurRadius: 16,
                    offset: const Offset(0, 6),
                  ),
                ]
              : null,
        ),
        child: Stack(
          children: [
            Center(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                mainAxisSize: MainAxisSize.min,
                children: [
                  SmoothStateSwitcher(
                    duration: AppMotion.micro,
                    child: isLaunching
                        ? Container(
                            key: const ValueKey('sq_fav_loading'),
                            width: 38,
                            height: 38,
                            decoration: BoxDecoration(
                              color: brandColor.withOpacity(0.18),
                              borderRadius: BorderRadius.circular(11),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.all(8),
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: brandColor,
                              ),
                            ),
                          )
                        : BrandIcon(
                            key: ValueKey('sq_${fav.uniqueKey}'),
                            name: fav.name,
                            targetPath: fav.targetPath,
                            url: fav.url,
                            isWeb: fav.isWeb,
                            size: 38,
                            borderRadius: 11,
                          ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    fav.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w700,
                      fontSize: 11,
                      height: 1.15,
                    ),
                  ),
                ],
              ),
            ),
            if (isSelected)
              const Positioned(
                top: 0,
                right: 0,
                child: Icon(
                  Icons.check_circle_rounded,
                  color: Color(0xFFEF4444),
                  size: 17,
                ),
              ),
          ],
        ),
      );
    }

    final tappableCard = GestureDetector(
      onTap: isLaunching
          ? null
          : () {
              if (_isSelectionMode) {
                _toggleFavoriteSelection(fav);
              } else {
                _launchFavoriteItem(fav);
              }
            },
      child: buildSquareBody(),
    );

    if (_isSelectionMode) {
      return AnimatedScale(
        scale: AppMotion.pressScale(
          context,
          pressed: isSelected,
          activeScale: 0.96,
        ),
        duration: AppMotion.duration(context, AppMotion.micro),
        curve: AppMotion.standardCurve,
        child: tappableCard,
      );
    }

    return DragTarget<int>(
      onWillAcceptWithDetails: (details) => details.data != index,
      onMove: (_) {
        if (_hoverTargetFavoriteIndex != index) {
          setState(() => _hoverTargetFavoriteIndex = index);
        }
      },
      onLeave: (_) {
        if (_hoverTargetFavoriteIndex == index) {
          setState(() => _hoverTargetFavoriteIndex = null);
        }
      },
      onAcceptWithDetails: (details) {
        final fromIdx = details.data;
        setState(() {
          _hoverTargetFavoriteIndex = null;
          _draggingFavoriteIndex = null;
        });
        _reorderFavorite(fromIdx, index);
      },
      builder: (ctx, candidateData, rejectedData) {
        return LongPressDraggable<int>(
          data: index,
          delay: const Duration(milliseconds: 220),
          onDragStarted: () {
            HapticFeedback.mediumImpact();
            setState(() => _draggingFavoriteIndex = index);
          },
          onDraggableCanceled: (_, __) {
            if (mounted) {
              setState(() {
                _draggingFavoriteIndex = null;
                _hoverTargetFavoriteIndex = null;
              });
            }
          },
          onDragCompleted: () {
            if (mounted) {
              setState(() {
                _draggingFavoriteIndex = null;
                _hoverTargetFavoriteIndex = null;
              });
            }
          },
          feedback: Material(
            color: Colors.transparent,
            child: SizedBox(
              width: 88,
              height: 88,
              child: buildSquareBody(isDraggingFeedback: true),
            ),
          ),
          childWhenDragging: Opacity(
            opacity: 0.32,
            child: buildSquareBody(),
          ),
          child: tappableCard,
        );
      },
    );
  }

  /// Pestaña 3: Juegos instalados (Steam y Epic Games) integrada en Aplicaciones.
  Widget _buildGamesTab({required bool isLandscape}) {
    final filtered = _filteredGames;

    return CustomScrollView(
      slivers: [
        SliverToBoxAdapter(
          child: Container(
            padding: EdgeInsets.symmetric(
              horizontal: isLandscape ? 12 : 14,
              vertical: isLandscape ? 6 : 10,
            ),
            color: const Color(0xFF0F1117).withOpacity(0.84),
            child: isLandscape
                ? Row(
                    children: [
                      Expanded(child: _buildGamesSearchField()),
                      const SizedBox(width: 8),
                      _buildGameFilterChip('Todos', 'ALL'),
                      const SizedBox(width: 6),
                      _buildGameFilterChip('Steam', 'STEAM'),
                      const SizedBox(width: 6),
                      _buildGameFilterChip('Epic', 'EPIC'),
                    ],
                  )
                : Column(
                    children: [
                      _buildGamesSearchField(),
                      const SizedBox(height: 8),
                      SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            _buildGameFilterChip('Todos', 'ALL'),
                            const SizedBox(width: 8),
                            _buildGameFilterChip('Steam', 'STEAM'),
                            const SizedBox(width: 8),
                            _buildGameFilterChip('Epic Games', 'EPIC'),
                          ],
                        ),
                      ),
                    ],
                  ),
          ),
        ),
        if (_isLoadingGames)
          const SliverFillRemaining(
            hasScrollBody: false,
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CircularProgressIndicator(color: Color(0xFF10B981)),
                  SizedBox(height: 14),
                  Text('Escaneando bibliotecas de Steam y Epic...',
                      style: TextStyle(color: Colors.white70)),
                ],
              ),
            ),
          )
        else if (_gamesErrorMessage != null)
          SliverFillRemaining(
            hasScrollBody: false,
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.error_outline,
                        size: 48, color: Color(0xFFEF4444)),
                    const SizedBox(height: 12),
                    Text(
                      _gamesErrorMessage!,
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: Colors.white),
                    ),
                    const SizedBox(height: 16),
                    ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF10B981)),
                      icon: const Icon(Icons.refresh, color: Colors.white),
                      label: const Text('Reintentar',
                          style: TextStyle(color: Colors.white)),
                      onPressed: _loadGames,
                    ),
                  ],
                ),
              ),
            ),
          )
        else if (filtered.isEmpty)
          const SliverFillRemaining(
            hasScrollBody: false,
            child: Center(
              child: Padding(
                padding: EdgeInsets.all(24),
                child: Text(
                  'No se encontraron juegos con ese filtro.',
                  style: TextStyle(color: Colors.white54, fontSize: 14),
                ),
              ),
            ),
          )
        else
          SliverPadding(
            padding: EdgeInsets.all(isLandscape ? 10 : 14),
            sliver: isLandscape
                ? SliverGrid(
                    gridDelegate:
                        const SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: 2,
                      mainAxisSpacing: 8,
                      crossAxisSpacing: 8,
                      mainAxisExtent: 74,
                    ),
                    delegate: SliverChildBuilderDelegate(
                      (ctx, index) => _buildGameTile(filtered[index]),
                      childCount: filtered.length,
                    ),
                  )
                : SliverList(
                    delegate: SliverChildBuilderDelegate(
                      (ctx, index) => Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: _buildGameTile(filtered[index]),
                      ),
                      childCount: filtered.length,
                    ),
                  ),
          ),
      ],
    );
  }

  Widget _buildGamesSearchField() {
    return TextField(
      onChanged: (val) => setState(() => _gamesSearchQuery = val.trim()),
      style: const TextStyle(color: Colors.white, fontSize: 14),
      decoration: InputDecoration(
        hintText: 'Buscar juego por título...',
        hintStyle: const TextStyle(color: Colors.white38, fontSize: 13.5),
        prefixIcon: const Icon(Icons.search, color: Colors.white54, size: 20),
        filled: true,
        fillColor: const Color(0xFF161A23),
        isDense: true,
        contentPadding:
            const EdgeInsets.symmetric(vertical: 10, horizontal: 14),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide.none,
        ),
      ),
    );
  }

  Widget _buildGameFilterChip(String label, String value) {
    final isSelected = _gamesPlatformFilter == value;
    return GestureDetector(
      onTap: () => setState(() => _gamesPlatformFilter = value),
      child: AnimatedContainer(
        duration: AppMotion.duration(context, AppMotion.micro),
        curve: AppMotion.standardCurve,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: isSelected ? const Color(0xFF6366F1) : const Color(0xFF161A23),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color:
                isSelected ? const Color(0xFF6366F1) : const Color(0xFF1E2230),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: isSelected ? Colors.white : Colors.white60,
            fontSize: 12,
            fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
          ),
        ),
      ),
    );
  }

  Widget _buildGameTile(Map<String, dynamic> game) {
    final isSteam = (game['platform'] as String?)?.toLowerCase() == 'steam';
    final cardId = game['id']?.toString() ?? game['game_id']?.toString() ?? '';
    final isLaunching = _launchingGameId == cardId;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFF161A23),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFF1E2230)),
      ),
      child: Row(
        children: [
          BrandIcon(
            name: isSteam ? 'Steam' : 'Epic Games',
            size: 40,
            borderRadius: 10,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  game['name']?.toString() ?? 'Desconocido',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.bold,
                    fontSize: 13.5,
                  ),
                ),
                const SizedBox(height: 3),
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: (isSteam
                                ? const Color(0xFF66C0F4)
                                : const Color(0xFF0078F2))
                            .withOpacity(0.15),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(
                        isSteam ? 'STEAM' : 'EPIC',
                        style: TextStyle(
                          color: isSteam
                              ? const Color(0xFF66C0F4)
                              : const Color(0xFF3B82F6),
                          fontSize: 9.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        'ID: ${game['game_id']}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            color: Colors.white38, fontSize: 10.5),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF10B981),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              minimumSize: const Size(64, 40),
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8)),
            ),
            onPressed: isLaunching ? null : () => _launchGame(game),
            child: isLaunching
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(
                        strokeWidth: 2, color: Colors.white),
                  )
                : const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.play_arrow, size: 16, color: Colors.white),
                      SizedBox(width: 3),
                      Text(
                        'Jugar',
                        style: TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.bold,
                            fontSize: 12),
                      ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }
}
