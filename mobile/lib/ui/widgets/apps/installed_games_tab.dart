import 'package:flutter/material.dart';

import '../../utils/app_motion.dart';
import '../brand_icon.dart';

/// Pestaña 3 de Aplicaciones: Biblioteca de juegos instalados (Steam y Epic Games).
class InstalledGamesTab extends StatelessWidget {
  final bool isLandscape;
  final List<Map<String, dynamic>> filteredGames;
  final bool isLoading;
  final String? errorMessage;
  final String platformFilter;
  final String? launchingGameId;
  final ValueChanged<String> onSearchChanged;
  final ValueChanged<String> onPlatformFilterChanged;
  final VoidCallback onRetryLoadGames;
  final ValueChanged<Map<String, dynamic>> onLaunchGame;

  const InstalledGamesTab({
    super.key,
    required this.isLandscape,
    required this.filteredGames,
    required this.isLoading,
    required this.errorMessage,
    required this.platformFilter,
    required this.launchingGameId,
    required this.onSearchChanged,
    required this.onPlatformFilterChanged,
    required this.onRetryLoadGames,
    required this.onLaunchGame,
  });

  @override
  Widget build(BuildContext context) {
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
                      Expanded(child: _buildSearchField()),
                      const SizedBox(width: 8),
                      _buildFilterChip(context, 'Todos', 'ALL'),
                      const SizedBox(width: 6),
                      _buildFilterChip(context, 'Steam', 'STEAM'),
                      const SizedBox(width: 6),
                      _buildFilterChip(context, 'Epic', 'EPIC'),
                    ],
                  )
                : Column(
                    children: [
                      _buildSearchField(),
                      const SizedBox(height: 8),
                      SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            _buildFilterChip(context, 'Todos', 'ALL'),
                            const SizedBox(width: 8),
                            _buildFilterChip(context, 'Steam', 'STEAM'),
                            const SizedBox(width: 8),
                            _buildFilterChip(context, 'Epic Games', 'EPIC'),
                          ],
                        ),
                      ),
                    ],
                  ),
          ),
        ),
        if (isLoading)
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
        else if (errorMessage != null)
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
                      errorMessage!,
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
                      onPressed: onRetryLoadGames,
                    ),
                  ],
                ),
              ),
            ),
          )
        else if (filteredGames.isEmpty)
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
                      (ctx, index) => _buildGameTile(filteredGames[index]),
                      childCount: filteredGames.length,
                    ),
                  )
                : SliverList(
                    delegate: SliverChildBuilderDelegate(
                      (ctx, index) => Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: _buildGameTile(filteredGames[index]),
                      ),
                      childCount: filteredGames.length,
                    ),
                  ),
          ),
      ],
    );
  }

  Widget _buildSearchField() {
    return TextField(
      onChanged: (val) => onSearchChanged(val.trim()),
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

  Widget _buildFilterChip(BuildContext context, String label, String value) {
    final isSelected = platformFilter == value;
    return GestureDetector(
      onTap: () => onPlatformFilterChanged(value),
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
    final isLaunching = launchingGameId == cardId;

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
            onPressed: isLaunching ? null : () => onLaunchGame(game),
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
