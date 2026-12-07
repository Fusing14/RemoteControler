import 'package:flutter/material.dart';

import '../../../services/favorite_apps_service.dart';
import '../../utils/app_motion.dart';
import '../brand_icon.dart';
import 'favorite_apps_section.dart';

/// Pestaña 1 de Aplicaciones: Acceso Rápido + Buscador + Abrir URL + Catálogo de apps del PC.
class InstalledAppsTab extends StatelessWidget {
  final bool isLandscape;
  final List<FavoriteApp> favorites;
  final bool isLoadingFavorites;
  final bool isSelectionMode;
  final Set<String> selectedFavoriteKeys;
  final String? launchingKey;
  final List<Map<String, dynamic>> filteredApps;
  final bool isLoadingApps;
  final String? appsErrorMessage;
  final bool Function(Map<String, dynamic>) isAppPinned;
  final VoidCallback onToggleSelectionHeader;
  final VoidCallback onAddFavoritePressed;
  final ValueChanged<FavoriteApp> onTapFavorite;
  final void Function(int oldIndex, int newIndex) onReorderFavorite;
  final ValueChanged<int> onRemoveFavoriteByIndex;
  final ValueChanged<String> onSearchChanged;
  final VoidCallback onOpenUrlPressed;
  final VoidCallback onRetryLoadApps;
  final ValueChanged<Map<String, dynamic>> onTogglePinApp;
  final ValueChanged<Map<String, dynamic>> onLaunchApp;

  const InstalledAppsTab({
    super.key,
    required this.isLandscape,
    required this.favorites,
    required this.isLoadingFavorites,
    required this.isSelectionMode,
    required this.selectedFavoriteKeys,
    required this.launchingKey,
    required this.filteredApps,
    required this.isLoadingApps,
    required this.appsErrorMessage,
    required this.isAppPinned,
    required this.onToggleSelectionHeader,
    required this.onAddFavoritePressed,
    required this.onTapFavorite,
    required this.onReorderFavorite,
    required this.onRemoveFavoriteByIndex,
    required this.onSearchChanged,
    required this.onOpenUrlPressed,
    required this.onRetryLoadApps,
    required this.onTogglePinApp,
    required this.onLaunchApp,
  });

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final isWide = constraints.maxWidth >= 600;
        final favCrossAxisCount = constraints.maxWidth >= 820
            ? 6
            : (isWide ? 5 : (constraints.maxWidth < 360 ? 3 : 4));

        return CustomScrollView(
          slivers: [
            SliverToBoxAdapter(
              child: FavoriteAppsSection(
                favorites: favorites,
                isLoading: isLoadingFavorites,
                isLandscape: isLandscape,
                isSelectionMode: isSelectionMode,
                selectedKeys: selectedFavoriteKeys,
                launchingKey: launchingKey,
                crossAxisCount: favCrossAxisCount,
                onToggleSelectionHeader: onToggleSelectionHeader,
                onAddPressed: onAddFavoritePressed,
                onTapFavorite: onTapFavorite,
                onReorder: onReorderFavorite,
                onRemoveByIndex: onRemoveFavoriteByIndex,
              ),
            ),

            // Buscador compacto + acción "Abrir URL" justo debajo
            SliverToBoxAdapter(
              child: Container(
                padding: EdgeInsets.fromLTRB(
                    14, isLandscape ? 6 : 10, 14, isLandscape ? 6 : 10),
                color: const Color(0xFF0F1117).withOpacity(0.84),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    TextField(
                      onChanged: (val) => onSearchChanged(val.trim()),
                      style: const TextStyle(color: Colors.white, fontSize: 14),
                      decoration: InputDecoration(
                        hintText:
                            'Buscar en ${filteredApps.length} aplicaciones del PC...',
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
                      onTap: onOpenUrlPressed,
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

            // Listado completo de aplicaciones escaneadas
            if (isLoadingApps)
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
            else if (appsErrorMessage != null)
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
                        Text(appsErrorMessage!,
                            textAlign: TextAlign.center,
                            style: const TextStyle(color: Colors.white)),
                        const SizedBox(height: 16),
                        ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFF6366F1)),
                          icon: const Icon(Icons.refresh, color: Colors.white),
                          label: const Text('Reintentar',
                              style: TextStyle(color: Colors.white)),
                          onPressed: onRetryLoadApps,
                        ),
                      ],
                    ),
                  ),
                ),
              )
            else if (filteredApps.isEmpty)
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
                              _buildInstalledAppTile(ctx, filteredApps[index]),
                          childCount: filteredApps.length,
                        ),
                      )
                    : SliverList(
                        delegate: SliverChildBuilderDelegate(
                          (ctx, index) => Padding(
                            padding: const EdgeInsets.only(bottom: 10),
                            child:
                                _buildInstalledAppTile(ctx, filteredApps[index]),
                          ),
                          childCount: filteredApps.length,
                        ),
                      ),
              ),
          ],
        );
      },
    );
  }

  Widget _buildInstalledAppTile(BuildContext context, Map<String, dynamic> app) {
    final appId = (app['app_id'] as String? ?? '').trim();
    final appName = (app['name'] as String? ?? 'Aplicación').trim();
    final launchKey = appId.isNotEmpty ? appId : appName;
    final isLaunching = launchingKey == launchKey;
    final isPinned = isAppPinned(app);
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
              onPressed: () => onTogglePinApp(app),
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
              onPressed: isLaunching ? null : () => onLaunchApp(app),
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
}
