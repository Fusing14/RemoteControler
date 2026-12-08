import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../crypto/key_manager.dart';
import '../../services/favorite_apps_service.dart';
import '../../transport/control_client.dart';
import '../utils/app_motion.dart';
import '../widgets/app_background.dart';
import '../widgets/apps/add_favorite_dialog.dart';
import '../widgets/apps/installed_apps_tab.dart';
import '../widgets/apps/installed_games_tab.dart';
import '../widgets/apps/processes_tab.dart';

/// Pantalla modular para listar y gestionar aplicaciones, webs y juegos en el PC:
/// Pestaña 1: Instaladas y Webs ("Mis Aplicaciones • Acceso Rápido" + Abrir URL + catálogo).
/// Pestaña 2: Abiertas (Task Manager para ventanas activas y procesos en 2º plano).
/// Pestaña 3: Juegos instalados (Steam y Epic Games).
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

  // Estado Apartado 1: Mis Aplicaciones / Acceso Rápido
  List<FavoriteApp> _favoriteApps = [];
  bool _isLoadingFavorites = true;
  final Set<String> _selectedFavoriteKeys = {};
  bool _selectionModeActive = false;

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
    setState(() => _favoriteApps = optimistic);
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
      } else if (mounted) {
        setState(() {
          _appsErrorMessage = res['message'] as String? ??
              'No se pudieron listar las aplicaciones.';
          _isLoadingApps = false;
        });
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
      } else if (mounted) {
        setState(() {
          _runningErrorMessage = res['message'] as String? ??
              'No se pudieron listar los procesos activos.';
          _isLoadingRunning = false;
        });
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
      final confirm = await showSmoothDialog<bool>(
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
        payload: {'pid': pid, 'force': force},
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
        payload: {'platform': platform, 'game_id': gameId},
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
              appBar: _buildAppBar(isLandscape: isLandscape),
              body: SafeArea(
                child: TabBarView(
                  children: [
                    InstalledAppsTab(
                      isLandscape: isLandscape,
                      favorites: _favoriteApps,
                      isLoadingFavorites: _isLoadingFavorites,
                      isSelectionMode: _isSelectionMode,
                      selectedFavoriteKeys: _selectedFavoriteKeys,
                      launchingKey: _launchingKey,
                      filteredApps: _filteredInstalledApps,
                      isLoadingApps: _isLoadingApps,
                      appsErrorMessage: _appsErrorMessage,
                      isAppPinned: _isAppPinned,
                      onToggleSelectionHeader: _toggleSelectionModeHeader,
                      onAddFavoritePressed: () => showAddFavoriteModal(
                        context,
                        apps: _apps,
                        isLoadingApps: _isLoadingApps,
                        isAppPinned: _isAppPinned,
                        onTogglePinApp: _togglePinInstalledApp,
                        onAddWeb: (name, rawUrl) async {
                          final updated =
                              await _favoritesService.addFavoriteWeb(
                            widget.hostId,
                            name: name,
                            url: rawUrl,
                          );
                          if (mounted) {
                            setState(() => _favoriteApps = updated);
                          }
                        },
                      ),
                      onTapFavorite: (fav) {
                        if (_isSelectionMode) {
                          _toggleFavoriteSelection(fav);
                        } else {
                          _launchFavoriteItem(fav);
                        }
                      },
                      onReorderFavorite: _reorderFavorite,
                      onRemoveFavoriteByIndex: _removeFavoriteByIndex,
                      onSearchChanged: (q) => setState(() => _searchQuery = q),
                      onOpenUrlPressed: () => showOpenUrlDialog(
                        context,
                        onOpenUrl: _openUrlOnPc,
                      ),
                      onRetryLoadApps: _loadInstalledApps,
                      onTogglePinApp: _togglePinInstalledApp,
                      onLaunchApp: _launchApp,
                    ),
                    ProcessesTab(
                      isLandscape: isLandscape,
                      filteredRunningApps: _filteredRunningApps,
                      isLoading: _isLoadingRunning,
                      errorMessage: _runningErrorMessage,
                      closingPid: _closingPid,
                      showBackgroundProcesses: _showBackgroundProcesses,
                      onSearchChanged: (q) =>
                          setState(() => _runningSearchQuery = q),
                      onToggleBackground: (val) =>
                          setState(() => _showBackgroundProcesses = val),
                      onRefresh: _loadRunningApps,
                      onCloseApp: _closeRunningApp,
                    ),
                    InstalledGamesTab(
                      isLandscape: isLandscape,
                      filteredGames: _filteredGames,
                      isLoading: _isLoadingGames,
                      errorMessage: _gamesErrorMessage,
                      platformFilter: _gamesPlatformFilter,
                      launchingGameId: _launchingGameId,
                      onSearchChanged: (q) =>
                          setState(() => _gamesSearchQuery = q),
                      onPlatformFilterChanged: (val) =>
                          setState(() => _gamesPlatformFilter = val),
                      onRetryLoadGames: _loadGames,
                      onLaunchGame: _launchGame,
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  PreferredSizeWidget _buildAppBar({required bool isLandscape}) {
    if (_isSelectionMode) {
      return AppBar(
        backgroundColor: const Color(0xFF1B1F30),
        elevation: 0,
        toolbarHeight: isLandscape ? 44 : 56,
        leading: IconButton(
          icon: const Icon(Icons.close_rounded, color: Colors.white),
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
      );
    }

    if (isLandscape) {
      return AppBar(
        backgroundColor: const Color(0xFF11141C).withOpacity(0.92),
        elevation: 0,
        toolbarHeight: 42,
        titleSpacing: 0,
        title: const TabBar(
          indicatorColor: Color(0xFF6366F1),
          indicatorWeight: 2.5,
          labelColor: Colors.white,
          unselectedLabelColor: Color(0xFF94A3B8),
          labelStyle: TextStyle(fontWeight: FontWeight.bold, fontSize: 12),
          tabs: [
            Tab(height: 38, text: 'Instaladas y Webs'),
            Tab(height: 38, text: 'Abiertas (Procesos)'),
            Tab(height: 38, text: 'Juegos instalados'),
          ],
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh, color: Colors.white70, size: 20),
            tooltip: 'Recargar',
            onPressed: _refreshAllTabs,
          ),
        ],
      );
    }

    return AppBar(
      backgroundColor: const Color(0xFF11141C).withOpacity(0.92),
      elevation: 0,
      title: const Text(
        'Aplicaciones, Webs y Juegos',
        style: TextStyle(
            fontSize: 16, fontWeight: FontWeight.bold, color: Colors.white),
      ),
      bottom: const TabBar(
        indicatorColor: Color(0xFF6366F1),
        indicatorWeight: 3,
        labelColor: Colors.white,
        unselectedLabelColor: Color(0xFF94A3B8),
        labelStyle: TextStyle(fontWeight: FontWeight.bold, fontSize: 11.5),
        tabs: [
          Tab(icon: Icon(Icons.apps_rounded, size: 19), text: 'Instaladas'),
          Tab(
            icon: Icon(Icons.view_carousel_rounded, size: 19),
            text: 'Abiertas',
          ),
          Tab(
            icon: Icon(Icons.sports_esports_rounded, size: 19),
            text: 'Juegos instalados',
          ),
        ],
      ),
      actions: [
        IconButton(
          icon: const Icon(Icons.refresh, color: Colors.white70),
          tooltip: 'Recargar aplicaciones, procesos y juegos',
          onPressed: _refreshAllTabs,
        ),
      ],
    );
  }

  void _refreshAllTabs() {
    _loadInstalledApps();
    _loadRunningApps();
    _loadGames();
  }
}
