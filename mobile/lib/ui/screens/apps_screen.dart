import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../crypto/key_manager.dart';
import '../../services/favorite_apps_service.dart';
import '../../transport/control_client.dart';

/// Pantalla para listar y gestionar aplicaciones en el PC:
/// Pestaña 1: Instaladas (PRIMER APARTADO: "Mis Aplicaciones / Acceso Rápido" personalizable + catálogo completo).
/// Pestaña 2: Abiertas (Task Manager para ver ventanas activas y cerrar/forzar cierre).
/// Totalmente responsiva para orientación vertical y horizontal (Landscape).
class AppsScreen extends StatefulWidget {
  final RemoteControlClient controlClient;
  final SecureStorageAdapter? storage;
  final String hostId;

  const AppsScreen({
    super.key,
    required this.controlClient,
    this.storage,
    this.hostId = 'default_host',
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

  // Estado Pestaña 1: Instaladas
  List<Map<String, dynamic>> _apps = [];
  bool _isLoadingApps = true;
  String? _appsErrorMessage;
  String _searchQuery = '';
  String? _launchingAppId;

  // Estado Pestaña 2: Abiertas en ejecución
  List<Map<String, dynamic>> _runningApps = [];
  bool _isLoadingRunning = true;
  String? _runningErrorMessage;
  String _runningSearchQuery = '';
  int? _closingPid;
  bool _showBackgroundProcesses = false;

  @override
  void initState() {
    super.initState();
    _loadFavoriteApps();
    _loadInstalledApps();
    _loadRunningApps();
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
                  : '"${fav.name}" añadida a Mis Aplicaciones (Acceso Rápido)',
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

  Future<void> _removeFavoriteApp(FavoriteApp fav) async {
    final updated = await _favoritesService.removeFavorite(
      widget.hostId,
      appId: fav.appId,
      name: fav.name,
      targetPath: fav.targetPath,
    );
    HapticFeedback.lightImpact();
    if (mounted) {
      setState(() => _favoriteApps = updated);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: const Color(0xFF334155),
          content: Text(
            '"${fav.name}" quitada del Acceso Rápido.',
            style: const TextStyle(color: Colors.white),
          ),
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  Future<void> _confirmRemoveFavorite(FavoriteApp fav) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF161A23),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Text(
          'Quitar de Mis Aplicaciones',
          style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
        ),
        content: Text(
          '¿Deseas quitar "${fav.name}" de tu panel de Acceso Rápido?',
          style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 13),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child:
                const Text('Cancelar', style: TextStyle(color: Colors.white54)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFFEF4444)),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Quitar', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await _removeFavoriteApp(fav);
    }
  }

  Future<void> _showAddFavoriteModal() async {
    String pickerSearch = '';
    final manualNameCtrl = TextEditingController();
    final manualPathCtrl = TextEditingController();
    String? manualError;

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
                    height: MediaQuery.of(ctx).size.height * 0.72,
                    child: Column(
                      children: [
                        const SizedBox(height: 10),
                        Container(
                          width: 40,
                          height: 4,
                          decoration: BoxDecoration(
                            color: Colors.white24,
                            borderRadius: BorderRadius.circular(2),
                          ),
                        ),
                        const SizedBox(height: 12),
                        const Padding(
                          padding: EdgeInsets.symmetric(horizontal: 16),
                          child: Row(
                            children: [
                              Icon(Icons.star_rounded,
                                  color: Color(0xFFF59E0B), size: 22),
                              SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  'Añadir a Mis Aplicaciones',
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
                        const SizedBox(height: 8),
                        const TabBar(
                          indicatorColor: Color(0xFFF59E0B),
                          labelColor: Colors.white,
                          unselectedLabelColor: Color(0xFF94A3B8),
                          tabs: [
                            Tab(text: 'Elegir del PC'),
                            Tab(text: 'Registrar App'),
                          ],
                        ),
                        Expanded(
                          child: TabBarView(
                            children: [
                              // Sub-pestaña A: Elegir con 1 toque desde el catálogo escaneado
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
                                        hintText: 'Filtrar apps del PC...',
                                        hintStyle: const TextStyle(
                                            color: Colors.white38),
                                        prefixIcon: const Icon(Icons.search,
                                            color: Colors.white54, size: 20),
                                        filled: true,
                                        fillColor: const Color(0xFF161A23),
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
                                                                    0.5)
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

                              // Sub-pestaña B: Registrar manualmente una app instalada
                              SingleChildScrollView(
                                padding: const EdgeInsets.all(16),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    const Text(
                                      'Registra una aplicación instalada en el PC por su nombre o acceso directo (.lnk / .exe) para lanzarla con 1 toque:',
                                      style: TextStyle(
                                          color: Color(0xFF94A3B8),
                                          fontSize: 12.5),
                                    ),
                                    const SizedBox(height: 14),
                                    TextField(
                                      controller: manualNameCtrl,
                                      style: const TextStyle(
                                          color: Colors.white, fontSize: 14),
                                      decoration: InputDecoration(
                                        labelText: 'Nombre de la aplicación *',
                                        labelStyle: const TextStyle(
                                            color: Color(0xFF94A3B8)),
                                        hintText:
                                            'Ej: Google Chrome, Spotify, Discord',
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
                                      controller: manualPathCtrl,
                                      style: const TextStyle(
                                          color: Colors.white, fontSize: 13),
                                      decoration: InputDecoration(
                                        labelText:
                                            'Ruta local (.lnk o .exe) — Opcional',
                                        labelStyle: const TextStyle(
                                            color: Color(0xFF94A3B8)),
                                        hintText:
                                            r'Ej: C:\ProgramData\...\Chrome.lnk',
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
                                    if (manualError != null) ...[
                                      const SizedBox(height: 10),
                                      Text(
                                        manualError!,
                                        style: const TextStyle(
                                            color: Color(0xFFEF4444),
                                            fontSize: 12),
                                      ),
                                    ],
                                    const SizedBox(height: 16),
                                    SizedBox(
                                      width: double.infinity,
                                      child: ElevatedButton.icon(
                                        style: ElevatedButton.styleFrom(
                                          backgroundColor:
                                              const Color(0xFFF59E0B),
                                          padding: const EdgeInsets.symmetric(
                                              vertical: 12),
                                          shape: RoundedRectangleBorder(
                                            borderRadius:
                                                BorderRadius.circular(10),
                                          ),
                                        ),
                                        icon: const Icon(Icons.push_pin_rounded,
                                            color: Colors.black87, size: 18),
                                        label: const Text(
                                          'Fijar en Acceso Rápido',
                                          style: TextStyle(
                                            color: Colors.black87,
                                            fontWeight: FontWeight.bold,
                                          ),
                                        ),
                                        onPressed: () async {
                                          final name =
                                              manualNameCtrl.text.trim();
                                          var path = manualPathCtrl.text.trim();
                                          if (name.isEmpty) {
                                            setSheetState(() => manualError =
                                                'Introduce el nombre de la aplicación.');
                                            return;
                                          }

                                          // Autocompletar desde el catálogo si coincide por nombre
                                          var resolvedId = name.toLowerCase();
                                          final match = _apps.where((a) {
                                            final n =
                                                (a['name'] as String? ?? '')
                                                    .toLowerCase();
                                            return n == name.toLowerCase();
                                          }).firstOrNull;
                                          if (match != null) {
                                            resolvedId =
                                                match['app_id'] as String? ??
                                                    resolvedId;
                                            if (path.isEmpty) {
                                              path = match['target_path']
                                                      as String? ??
                                                  '';
                                            }
                                          }

                                          try {
                                            final updated =
                                                await _favoritesService
                                                    .addFavorite(
                                              widget.hostId,
                                              FavoriteApp(
                                                appId: resolvedId,
                                                name: name,
                                                targetPath: path,
                                                platform: 'SYSTEM',
                                              ),
                                            );
                                            if (mounted) {
                                              setState(() =>
                                                  _favoriteApps = updated);
                                            }
                                            if (sheetCtx.mounted) {
                                              Navigator.pop(sheetCtx);
                                            }
                                          } catch (e) {
                                            setSheetState(() => manualError = e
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

    setState(() => _launchingAppId = launchKey);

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
        setState(() => _launchingAppId = null);
      }
    }
  }

  Future<void> _launchFavoriteApp(FavoriteApp fav) async {
    final launchKey = fav.appId.isNotEmpty ? fav.appId : fav.name;
    setState(() => _launchingAppId = launchKey);

    try {
      final res = await widget.controlClient.sendCommand(
        commandId: 'APP_LAUNCH',
        payload: fav.toLaunchPayload(),
      );

      final status = res['status'] as String?;
      if (mounted) {
        if (status == 'SUCCESS') {
          HapticFeedback.lightImpact();
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              backgroundColor: const Color(0xFF10B981),
              content: Text(
                'Abriendo ${fav.name} en el PC...',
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
        setState(() => _launchingAppId = null);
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
    return DefaultTabController(
      length: 2,
      child: Scaffold(
        backgroundColor: const Color(0xFF090A0F),
        appBar: AppBar(
          backgroundColor: const Color(0xFF11141C),
          elevation: 0,
          title: const Text(
            'Gestor de Aplicaciones',
            style: TextStyle(
                fontSize: 16, fontWeight: FontWeight.bold, color: Colors.white),
          ),
          bottom: const TabBar(
            indicatorColor: Color(0xFF6366F1),
            indicatorWeight: 3,
            labelColor: Colors.white,
            unselectedLabelColor: Color(0xFF94A3B8),
            labelStyle: TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
            tabs: [
              Tab(
                icon: Icon(Icons.apps_rounded, size: 20),
                text: 'Instaladas (Abrir)',
              ),
              Tab(
                icon: Icon(Icons.view_carousel_rounded, size: 20),
                text: 'Abiertas (Cerrar)',
              ),
            ],
          ),
          actions: [
            IconButton(
              icon: const Icon(Icons.refresh, color: Colors.white70),
              tooltip: 'Recargar aplicaciones y procesos',
              onPressed: () {
                _loadInstalledApps();
                _loadRunningApps();
              },
            ),
          ],
        ),
        body: SafeArea(
          child: TabBarView(
            children: [
              _buildInstalledTab(),
              _buildRunningTab(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildInstalledTab() {
    final filtered = _filteredInstalledApps;

    return LayoutBuilder(
      builder: (context, constraints) {
        final isWide = constraints.maxWidth >= 600;
        final favCrossAxisCount =
            constraints.maxWidth >= 820 ? 4 : (isWide ? 3 : 2);

        return CustomScrollView(
          slivers: [
            // =================================================================
            // PRIMER APARTADO: MIS APLICACIONES / ACCESO RÁPIDO (1 SOLO TOQUE)
            // =================================================================
            SliverToBoxAdapter(
              child: Container(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
                decoration: const BoxDecoration(
                  color: Color(0xFF0E111A),
                  border: Border(
                    bottom: BorderSide(color: Color(0xFF1E2230)),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.star_rounded,
                            color: Color(0xFFF59E0B), size: 18),
                        const SizedBox(width: 6),
                        const Expanded(
                          child: Text(
                            'MIS APLICACIONES • ACCESO RÁPIDO',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: Color(0xFFF8FAFC),
                              fontSize: 11.5,
                              fontWeight: FontWeight.w800,
                              letterSpacing: 1.0,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        TextButton.icon(
                          style: TextButton.styleFrom(
                            backgroundColor:
                                const Color(0xFFF59E0B).withOpacity(0.15),
                            foregroundColor: const Color(0xFFF59E0B),
                            padding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 6),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(8),
                            ),
                          ),
                          icon: const Icon(Icons.add_rounded, size: 16),
                          label: const Text(
                            '+ Añadir aplicación',
                            style: TextStyle(
                                fontSize: 12, fontWeight: FontWeight.bold),
                          ),
                          onPressed: _showAddFavoriteModal,
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    if (_isLoadingFavorites)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 12),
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
                              horizontal: 14, vertical: 12),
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
                                  color: Color(0xFFF59E0B), size: 22),
                              SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  'Fija tus apps favoritas para abrirlas en 1 toque. Pulsa "+ Añadir aplicación" o la estrella ⭐ en cualquier programa de la lista.',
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
                          childAspectRatio: isWide ? 3.2 : 2.6,
                        ),
                        itemBuilder: (_, idx) {
                          final fav = _favoriteApps[idx];
                          final key =
                              fav.appId.isNotEmpty ? fav.appId : fav.name;
                          final isLaunching = _launchingAppId == key;

                          return Material(
                            color: const Color(0xFF161A23),
                            borderRadius: BorderRadius.circular(12),
                            child: InkWell(
                              borderRadius: BorderRadius.circular(12),
                              onTap: isLaunching
                                  ? null
                                  : () => _launchFavoriteApp(fav),
                              onLongPress: () => _confirmRemoveFavorite(fav),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 10, vertical: 6),
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(12),
                                  border: Border.all(
                                    color: const Color(0xFFF59E0B)
                                        .withOpacity(0.35),
                                  ),
                                ),
                                child: Row(
                                  children: [
                                    Container(
                                      width: 32,
                                      height: 32,
                                      decoration: BoxDecoration(
                                        color: const Color(0xFFF59E0B)
                                            .withOpacity(0.15),
                                        borderRadius: BorderRadius.circular(8),
                                      ),
                                      child: isLaunching
                                          ? const Padding(
                                              padding: EdgeInsets.all(7),
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2,
                                                color: Color(0xFFF59E0B),
                                              ),
                                            )
                                          : const Icon(Icons.rocket_launch_rounded,
                                              color: Color(0xFFF59E0B),
                                              size: 18),
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        fav.name,
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontWeight: FontWeight.bold,
                                          fontSize: 12.5,
                                        ),
                                      ),
                                    ),
                                    InkWell(
                                      borderRadius: BorderRadius.circular(12),
                                      onTap: () => _removeFavoriteApp(fav),
                                      child: const Padding(
                                        padding: EdgeInsets.all(4),
                                        child: Icon(Icons.close_rounded,
                                            color: Colors.white38, size: 16),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                  ],
                ),
              ),
            ),

            // =================================================================
            // BUSCADOR DEL CATÁLOGO COMPLETO DE APLICACIONES DETECTADAS
            // =================================================================
            SliverToBoxAdapter(
              child: Container(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
                color: const Color(0xFF0F1117),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'TODAS LAS APLICACIONES DEL PC (${filtered.length})',
                      style: const TextStyle(
                        color: Color(0xFF64748B),
                        fontSize: 11,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 1.1,
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      onChanged: (val) =>
                          setState(() => _searchQuery = val.trim()),
                      style: const TextStyle(color: Colors.white, fontSize: 14),
                      decoration: InputDecoration(
                        hintText: 'Buscar aplicación instalada...',
                        hintStyle: const TextStyle(
                            color: Colors.white38, fontSize: 14),
                        prefixIcon: const Icon(Icons.search,
                            color: Colors.white54, size: 20),
                        filled: true,
                        fillColor: const Color(0xFF161A23),
                        contentPadding: const EdgeInsets.symmetric(
                            vertical: 0, horizontal: 16),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: BorderSide.none,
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
                      SizedBox(height: 16),
                      Text('Explorando programas en el PC...',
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
                padding: const EdgeInsets.all(16),
                sliver: isWide
                    ? SliverGrid(
                        gridDelegate:
                            const SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: 2,
                          mainAxisSpacing: 10,
                          crossAxisSpacing: 10,
                          mainAxisExtent: 76,
                        ),
                        delegate: SliverChildBuilderDelegate(
                          (ctx, index) => _buildInstalledAppTile(filtered[index]),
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
    final isLaunching = _launchingAppId == launchKey;
    final isPinned = _isAppPinned(app);

    return Container(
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
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
        leading: Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            color: const Color(0xFF6366F1).withOpacity(0.12),
            borderRadius: BorderRadius.circular(10),
          ),
          child: const Icon(Icons.launch_rounded,
              color: Color(0xFF6366F1), size: 20),
        ),
        title: Text(
          appName,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
              color: Colors.white, fontWeight: FontWeight.bold, fontSize: 13.5),
        ),
        subtitle: Text(
          app['target_path'] as String? ?? 'Acceso directo de Windows',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 11),
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              icon: Icon(
                isPinned ? Icons.star_rounded : Icons.star_outline_rounded,
                color: isPinned ? const Color(0xFFF59E0B) : Colors.white38,
                size: 22,
              ),
              tooltip: isPinned
                  ? 'Quitar de Mis Aplicaciones'
                  : 'Añadir a Mis Aplicaciones',
              onPressed: () => _togglePinInstalledApp(app),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF6366F1),
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                minimumSize: const Size(56, 34),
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

  Widget _buildRunningTab() {
    final filtered = _filteredRunningApps;
    final primaryApps =
        filtered.where((a) => a['category'] == 'primary').toList();
    final backgroundApps =
        filtered.where((a) => a['category'] == 'background').toList();

    return Column(
      children: [
        // Campo de búsqueda en vivo para aplicaciones abiertas
        Container(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          color: const Color(0xFF0F1117),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  onChanged: (val) =>
                      setState(() => _runningSearchQuery = val.trim()),
                  style: const TextStyle(color: Colors.white, fontSize: 14),
                  decoration: InputDecoration(
                    hintText: 'Buscar en apps activas o ventanas...',
                    hintStyle:
                        const TextStyle(color: Colors.white38, fontSize: 14),
                    prefixIcon: const Icon(Icons.search,
                        color: Colors.white54, size: 20),
                    filled: true,
                    fillColor: const Color(0xFF161A23),
                    contentPadding:
                        const EdgeInsets.symmetric(vertical: 0, horizontal: 16),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
              ),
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
                onPressed: _isLoadingRunning ? null : _loadRunningApps,
              ),
            ],
          ),
        ),

        // Barra de estado y filtro de procesos secundarios (Wrap para evitar overflow)
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
          color: const Color(0xFF0F1117),
          child: Wrap(
            spacing: 8,
            runSpacing: 6,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                decoration: BoxDecoration(
                  color: const Color(0xFF10B981).withOpacity(0.15),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  'Apps en Primer Plano: ${primaryApps.length}',
                  style: const TextStyle(
                    color: Color(0xFF10B981),
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              FilterChip(
                label: Text(
                  'Procesos Secundarios (${backgroundApps.length})',
                  style: TextStyle(
                    color: _showBackgroundProcesses
                        ? Colors.white
                        : const Color(0xFF94A3B8),
                    fontSize: 12,
                    fontWeight: _showBackgroundProcesses
                        ? FontWeight.bold
                        : FontWeight.normal,
                  ),
                ),
                selected: _showBackgroundProcesses,
                onSelected: (val) =>
                    setState(() => _showBackgroundProcesses = val),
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
                      SizedBox(height: 16),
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
                            final isWide = constraints.maxWidth >= 680;
                            final cardWidth = isWide
                                ? (constraints.maxWidth - 42) / 2
                                : constraints.maxWidth - 32;

                            return ListView(
                              padding: const EdgeInsets.all(16),
                              children: [
                                // Encabezado Ventanas Principales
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

                                // Sección Procesos Secundarios (si está activada)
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
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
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
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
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
}
