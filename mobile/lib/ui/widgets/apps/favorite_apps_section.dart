import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../services/favorite_apps_service.dart';
import '../../utils/app_motion.dart';
import '../brand_icon.dart';

/// Apartado superior "MIS APLICACIONES • ACCESO RÁPIDO" con tarjetas cuadradas (1:1)
/// arrastrables para reordenar o soltar en la papelera, y modo de selección múltiple.
class FavoriteAppsSection extends StatefulWidget {
  final List<FavoriteApp> favorites;
  final bool isLoading;
  final bool isLandscape;
  final bool isSelectionMode;
  final Set<String> selectedKeys;
  final String? launchingKey;
  final int crossAxisCount;
  final VoidCallback onToggleSelectionHeader;
  final VoidCallback onAddPressed;
  final ValueChanged<FavoriteApp> onTapFavorite;
  final void Function(int oldIndex, int newIndex) onReorder;
  final ValueChanged<int> onRemoveByIndex;

  const FavoriteAppsSection({
    super.key,
    required this.favorites,
    required this.isLoading,
    required this.isLandscape,
    required this.isSelectionMode,
    required this.selectedKeys,
    required this.launchingKey,
    required this.crossAxisCount,
    required this.onToggleSelectionHeader,
    required this.onAddPressed,
    required this.onTapFavorite,
    required this.onReorder,
    required this.onRemoveByIndex,
  });

  @override
  State<FavoriteAppsSection> createState() => _FavoriteAppsSectionState();
}

class _FavoriteAppsSectionState extends State<FavoriteAppsSection> {
  int? _draggingIndex;
  int? _hoverTargetIndex;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: EdgeInsets.fromLTRB(
          14, widget.isLandscape ? 8 : 12, 14, widget.isLandscape ? 8 : 12),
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
              if (widget.favorites.isNotEmpty) ...[
                const SizedBox(width: 4),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  icon: Icon(
                    widget.isSelectionMode
                        ? Icons.close_rounded
                        : Icons.checklist_rounded,
                    color: widget.isSelectionMode
                        ? const Color(0xFFEF4444)
                        : const Color(0xFF94A3B8),
                    size: 19,
                  ),
                  tooltip: widget.isSelectionMode
                      ? 'Salir de selección'
                      : 'Seleccionar para eliminar',
                  onPressed: widget.onToggleSelectionHeader,
                ),
              ],
              const SizedBox(width: 4),
              TextButton.icon(
                style: TextButton.styleFrom(
                  backgroundColor: const Color(0xFFF59E0B).withOpacity(0.15),
                  foregroundColor: const Color(0xFFF59E0B),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  minimumSize: const Size(48, 36),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
                icon: const Icon(Icons.add_rounded, size: 16),
                label: const Text(
                  'Añadir',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
                ),
                onPressed: widget.onAddPressed,
              ),
            ],
          ),
          // Zona de papelera visible solo mientras se arrastra una tarjeta
          AnimatedSize(
            duration: AppMotion.duration(context, AppMotion.micro),
            curve: AppMotion.standardCurve,
            child: _draggingIndex != null
                ? Padding(
                    padding: const EdgeInsets.only(top: 6, bottom: 2),
                    child: DragTarget<int>(
                      onWillAcceptWithDetails: (_) => true,
                      onAcceptWithDetails: (details) {
                        final idx = details.data;
                        setState(() {
                          _draggingIndex = null;
                          _hoverTargetIndex = null;
                        });
                        widget.onRemoveByIndex(idx);
                      },
                      builder: (ctx, candidateData, rejectedData) {
                        final isHot = candidateData.isNotEmpty;
                        return AnimatedContainer(
                          duration: AppMotion.duration(context, AppMotion.micro),
                          curve: AppMotion.standardCurve,
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 9),
                          decoration: BoxDecoration(
                            color: isHot
                                ? const Color(0xFFEF4444).withOpacity(0.28)
                                : const Color(0xFFEF4444).withOpacity(0.12),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: const Color(0xFFEF4444)
                                  .withOpacity(isHot ? 0.95 : 0.45),
                              width: isHot ? 1.8 : 1.1,
                            ),
                          ),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(
                                Icons.delete_outline_rounded,
                                color: isHot
                                    ? Colors.white
                                    : const Color(0xFFFCA5A5),
                                size: 18,
                              ),
                              const SizedBox(width: 6),
                              Flexible(
                                child: Text(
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
          if (widget.isLoading)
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
          else if (widget.favorites.isEmpty)
            InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: widget.onAddPressed,
              child: Container(
                width: double.infinity,
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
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
              itemCount: widget.favorites.length,
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: widget.crossAxisCount,
                mainAxisSpacing: 8,
                crossAxisSpacing: 8,
                childAspectRatio: 1.0,
              ),
              itemBuilder: (_, idx) {
                final fav = widget.favorites[idx];
                return _buildDraggableSquareCard(fav: fav, index: idx);
              },
            ),
        ],
      ),
    );
  }

  Widget _buildDraggableSquareCard({
    required FavoriteApp fav,
    required int index,
  }) {
    final isLaunching = widget.launchingKey == fav.uniqueKey;
    final isSelected = widget.selectedKeys.contains(fav.uniqueKey);
    final isHoverTarget = _hoverTargetIndex == index;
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
      onTap: isLaunching ? null : () => widget.onTapFavorite(fav),
      child: buildSquareBody(),
    );

    if (widget.isSelectionMode) {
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
        if (_hoverTargetIndex != index) {
          setState(() => _hoverTargetIndex = index);
        }
      },
      onLeave: (_) {
        if (_hoverTargetIndex == index) {
          setState(() => _hoverTargetIndex = null);
        }
      },
      onAcceptWithDetails: (details) {
        final fromIdx = details.data;
        setState(() {
          _hoverTargetIndex = null;
          _draggingIndex = null;
        });
        widget.onReorder(fromIdx, index);
      },
      builder: (ctx, candidateData, rejectedData) {
        return LongPressDraggable<int>(
          data: index,
          delay: const Duration(milliseconds: 220),
          onDragStarted: () {
            HapticFeedback.mediumImpact();
            setState(() => _draggingIndex = index);
          },
          onDraggableCanceled: (_, __) {
            if (mounted) {
              setState(() {
                _draggingIndex = null;
                _hoverTargetIndex = null;
              });
            }
          },
          onDragCompleted: () {
            if (mounted) {
              setState(() {
                _draggingIndex = null;
                _hoverTargetIndex = null;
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
}
