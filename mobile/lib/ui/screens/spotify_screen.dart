import 'dart:async';
import '../utils/spotify_route_observer.dart';
import '../../services/spotify_status_requests.dart';
import '../widgets/standby_wrapper.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../protocol/remote_models.dart';
import '../../transport/control_client.dart';
import '../utils/app_motion.dart';
import '../widgets/app_background.dart';
import '../widgets/brand_icon.dart';

/// Pantalla completa dedicada al controlador de Spotify.
/// - Zona Principal (Izquierda en horizontal / Superior en vertical):
///   Carátula con transición suave, título/artista, barra de progreso interactiva
///   (`FontFeature.tabularFigures()`), controles cómodos a una mano (Anterior, Play/Pausa,
///   Siguiente, Aleatorio, Repetir) y control rápido de volumen.
/// - Columna Derecha (en horizontal) / Sección Inferior (en vertical):
///   1) Justo encima de la cola: Letra de la canción (sincronizada o plana si está disponible).
///   2) Abajo a la derecha: Cola de reproducción con próximas canciones.
/// - Sin condiciones de carrera (`_stateEpoch` + actualización optimista + interpolación 1s).
class SpotifyScreen extends StatefulWidget {
  final RemoteControlClient controlClient;

  const SpotifyScreen({
    super.key,
    required this.controlClient,
  });

  @override
  State<SpotifyScreen> createState() => _SpotifyScreenState();
}

class _SpotifyScreenState extends State<SpotifyScreen>
    with WidgetsBindingObserver, RouteAware {
  static const Color _spotifyGreen = Color(0xFF1DB954);
  static const Color _cardSurface = Color(0xFF141824);
  static const Color _cardBorder = Color(0xFF1E2436);
  static const List<FontFeature> _tabularFigures = [
    FontFeature.tabularFigures(),
  ];

  ModalRoute<dynamic>? _route;
  StreamSubscription<DeckConnectionState>? _connection;
  final _requests = SpotifyStatusRequests();
  Object? get _visibleChannel =>
      _visible ? widget.controlClient.sessionIdentity : null;
  bool _covered = false;
  bool get _visible =>
      mounted &&
      !_covered &&
      !StandbyController.notifier.value.isStandbyActive &&
      _route?.isCurrent == true &&
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed &&
      widget.controlClient.isConnected;

  void _syncVisibility() {
    final channel = _visibleChannel;
    if (!_requests.update(channel)) return;
    ++_stateEpoch;
    _stopTimers();
    if (channel != null) {
      setState(() {
        _status = null;
        _lastTrackId = null;
        _isLoading = true;
        _errorMessage = null;
      });
      _fetchStatus();
      _startTimers();
    } else {
      setState(() {
        _status = null;
        _lastTrackId = null;
        _isLoading = false;
        _errorMessage = 'Spotify no disponible en esta sesión.';
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (route != null && route != _route) {
      spotifyRouteObserver.unsubscribe(this);
      _route = route;
      spotifyRouteObserver.subscribe(this, route);
      _syncVisibility();
    }
  }

  @override
  void didPushNext() {
    _covered = true;
    _syncVisibility();
  }

  @override
  void didPopNext() {
    _covered = false;
    _syncVisibility();
  }

  @override
  void didPop() {
    _covered = true;
    _syncVisibility();
  }

  Timer? _pollTimer;
  Timer? _progressTickTimer;
  final ScrollController _lyricsScrollController = ScrollController();

  bool _isLoading = true;
  bool _isSendingAction = false;
  int _stateEpoch = 0;
  String? _errorMessage;
  SpotifyStatusSnapshot? _status;

  int _localProgressMs = 0;
  int _progressAnchorMs = 0;
  DateTime _progressAnchorAt = DateTime.now();
  bool _isDraggingSeek = false;
  double _dragSeekMs = 0.0;
  bool _isDraggingVolume = false;
  double _dragVolume = 50.0;
  int _lastScrolledLyricIdx = -1;
  String? _lastTrackId;
  List<GlobalKey> _lyricLineKeys = const [];
  DateTime? _manualScrollPauseUntil;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    StandbyController.notifier.addListener(_syncVisibility);
    _connection =
        widget.controlClient.stateStream.listen((_) => _syncVisibility());
  }

  @override
  void didUpdateWidget(SpotifyScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(widget.controlClient, oldWidget.controlClient)) return;
    _connection?.cancel();
    _connection =
        widget.controlClient.stateStream.listen((_) => _syncVisibility());
    _status = null;
    _lastTrackId = null;
    _requests.update(null);
    _syncVisibility();
  }

  @override
  void dispose() {
    _stopTimers();
    spotifyRouteObserver.unsubscribe(this);
    _connection?.cancel();
    StandbyController.notifier.removeListener(_syncVisibility);
    _lyricsScrollController.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _syncVisibility();
  }

  void _startTimers() {
    if (!_visible) return;
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(
      const Duration(milliseconds: 1800),
      (_) => _fetchStatus(),
    );

    _progressTickTimer?.cancel();
    _progressTickTimer = Timer.periodic(
      const Duration(milliseconds: 250),
      (_) => _onLocalProgressTick(),
    );
  }

  void _stopTimers() {
    _pollTimer?.cancel();
    _pollTimer = null;
    _progressTickTimer?.cancel();
    _progressTickTimer = null;
  }

  void _syncProgressAnchor(int progressMs) {
    _progressAnchorMs = progressMs;
    _progressAnchorAt = DateTime.now();
    _localProgressMs = progressMs;
  }

  void _onLocalProgressTick() {
    final snap = _status;
    if (!mounted || snap == null || _isDraggingSeek) return;
    if (!snap.connected || !snap.hasActiveTrack || !snap.isPlaying) return;
    if (snap.durationMs <= 0) return;

    final elapsed = DateTime.now().difference(_progressAnchorAt).inMilliseconds;
    final nextMs = (_progressAnchorMs + elapsed).clamp(0, snap.durationMs);
    if (nextMs != _localProgressMs) {
      final prevActiveIdx = snap.lyrics.activeLineIndex(_localProgressMs);
      final nextActiveIdx = snap.lyrics.activeLineIndex(nextMs);
      setState(() => _localProgressMs = nextMs);
      if (nextActiveIdx != prevActiveIdx) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _status != null) {
            _maybeScrollToActiveLyric(_status!);
          }
        });
      }
    }
  }

  int get _effectiveProgressMs {
    final snap = _status;
    if (snap == null) return 0;
    if (_isDraggingSeek) return _dragSeekMs.round().clamp(0, snap.durationMs);
    return _localProgressMs.clamp(
      0,
      snap.durationMs > 0 ? snap.durationMs : 86400000,
    );
  }

  void _ensureLyricKeys(SpotifyStatusSnapshot snap) {
    final count = snap.lyrics.lines.length;
    if (_lyricLineKeys.length != count) {
      _lyricLineKeys = List<GlobalKey>.generate(count, (_) => GlobalKey());
    }
  }

  void _maybeScrollToActiveLyric(
    SpotifyStatusSnapshot snap, {
    bool force = false,
  }) {
    if (!snap.lyrics.available || !snap.lyrics.synced) return;
    if (!force &&
        _manualScrollPauseUntil != null &&
        DateTime.now().isBefore(_manualScrollPauseUntil!)) {
      return;
    }
    final activeIdx = snap.lyrics.activeLineIndex(_effectiveProgressMs);
    if (activeIdx < 0 || (!force && activeIdx == _lastScrolledLyricIdx)) return;
    if (activeIdx >= _lyricLineKeys.length) return;

    final lineContext = _lyricLineKeys[activeIdx].currentContext;
    if (lineContext == null) return;
    _lastScrolledLyricIdx = activeIdx;

    final dur = AppMotion.duration(context, AppMotion.state);
    Scrollable.ensureVisible(
      lineContext,
      alignment: 0.45,
      duration: dur,
      curve: AppMotion.standardCurve,
    );
  }

  Future<void> _fetchStatus({bool force = false}) async {
    if (!_visible) return;
    if (_isSendingAction && !force) return;
    final revision = _requests.begin();
    if (revision == null) return;
    final requestEpoch = _stateEpoch;
    bool current() =>
        _requests.current(revision, _visibleChannel) &&
        requestEpoch == _stateEpoch;

    try {
      final res =
          await widget.controlClient.getSpotifyStatus(lyricsVisible: current);
      if (!current()) return;

      final status = res['status'] as String?;
      if (status == 'SUCCESS') {
        final rawData = res['data'];
        final data = rawData is Map<String, dynamic>
            ? rawData
            : (rawData is Map
                ? rawData.map((k, v) => MapEntry(k.toString(), v))
                : const <String, dynamic>{});
        final snap = SpotifyStatusSnapshot.fromJson(data);
        final trackChanged = snap.trackId != _lastTrackId;

        setState(() {
          _status = snap;
          _isLoading = false;
          _errorMessage = null;
          if (!_isDraggingSeek) {
            _syncProgressAnchor(snap.progressMs);
          }
          if (!_isDraggingVolume) {
            _dragVolume = snap.volumePercent.toDouble();
          }
          if (trackChanged) {
            _lastTrackId = snap.trackId;
            _lastScrolledLyricIdx = -1;
            _manualScrollPauseUntil = null;
            _lyricLineKeys = List<GlobalKey>.generate(
              snap.lyrics.lines.length,
              (_) => GlobalKey(),
            );
          } else {
            _ensureLyricKeys(snap);
          }
        });

        if (trackChanged && _lyricsScrollController.hasClients) {
          _lyricsScrollController.jumpTo(0.0);
        }
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _status != null) {
            _maybeScrollToActiveLyric(_status!, force: trackChanged);
          }
        });
      } else {
        final code = res['error_code']?.toString();
        final msg = res['message']?.toString() ??
            'No se pudo obtener el estado de Spotify.';
        setState(() {
          _errorMessage =
              (code != null && code.isNotEmpty) ? '$msg ($code)' : msg;
          _isLoading = false;
        });
      }
    } catch (e) {
      if (current()) {
        setState(() {
          _errorMessage = e
              .toString()
              .replaceAll('NetworkConnectionException: ', '')
              .replaceAll('Exception: ', '');
          _isLoading = false;
        });
      }
    } finally {
      if (_requests.finish(revision) && _visible) unawaited(_fetchStatus());
    }
  }

  SpotifyStatusSnapshot? _applyOptimisticAction(
    SpotifyStatusSnapshot? current,
    String action, {
    int? positionMs,
    int? volumePercent,
  }) {
    if (current == null) return null;
    switch (action) {
      case 'play_pause':
        return current.copyWith(isPlaying: !current.isPlaying);
      case 'toggle_shuffle':
        return current.copyWith(shuffleState: !current.shuffleState);
      case 'cycle_repeat':
        return current.copyWith(
          repeatState: SpotifyStatusSnapshot.nextRepeatState(
            current.repeatState,
          ),
        );
      case 'seek':
        if (positionMs != null) {
          return current.copyWith(progressMs: positionMs);
        }
        return current;
      case 'set_volume':
        if (volumePercent != null) {
          return current.copyWith(volumePercent: volumePercent.clamp(0, 100));
        }
        return current;
      case 'toggle_like':
        return current.copyWith(isLiked: !(current.isLiked == true));
      default:
        return current;
    }
  }

  Future<void> _sendAction(
    String action, {
    int? positionMs,
    int? volumePercent,
  }) async {
    if (_isSendingAction || !_visible) return;
    HapticFeedback.lightImpact();
    _pollTimer?.cancel();

    final previousStatus = _status;
    final previousProgress = _localProgressMs;
    final optimistic = _applyOptimisticAction(
      previousStatus,
      action,
      positionMs: positionMs,
      volumePercent: volumePercent,
    );
    final epoch = ++_stateEpoch;
    bool current() => _visible && _stateEpoch == epoch;

    setState(() {
      _isSendingAction = true;
      _errorMessage = null;
      if (optimistic != null) {
        _status = optimistic;
      }
      if (action == 'seek' && positionMs != null) {
        _syncProgressAnchor(positionMs);
        _lastScrolledLyricIdx = -1;
        _manualScrollPauseUntil = null;
      }
      if (action == 'set_volume' && volumePercent != null) {
        _dragVolume = volumePercent.clamp(0, 100).toDouble();
      }
    });

    bool succeeded = false;
    try {
      final res = await widget.controlClient.sendSpotifyAction(
        action,
        positionMs: positionMs,
        volumePercent: volumePercent,
      );
      if (!current()) return;
      final status = res['status'] as String?;
      if (status == 'SUCCESS') {
        succeeded = true;
        final data = res['data'] as Map<String, dynamic>? ?? const {};
        if (mounted && _status != null) {
          setState(() {
            _status = _status!.copyWith(
              isPlaying: data['is_playing'] is bool
                  ? data['is_playing'] as bool
                  : _status!.isPlaying,
              shuffleState: data['shuffle_state'] is bool
                  ? data['shuffle_state'] as bool
                  : _status!.shuffleState,
              repeatState: data['repeat_state'] is String
                  ? data['repeat_state'] as String
                  : _status!.repeatState,
              volumePercent: data['volume_percent'] is num
                  ? (data['volume_percent'] as num).toInt()
                  : _status!.volumePercent,
              isLiked: data['is_liked'] is bool
                  ? data['is_liked'] as bool
                  : _status!.isLiked,
            );
          });
        }
      } else if (mounted) {
        setState(() {
          _status = previousStatus;
          _localProgressMs = previousProgress;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: const Color(0xFFEF4444),
            content: Text(
              res['message'] as String? ?? 'Acción de Spotify rechazada.',
              style: const TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.w600,
              ),
            ),
            duration: const Duration(seconds: 2),
          ),
        );
      }
    } catch (e) {
      if (current()) {
        setState(() {
          _status = previousStatus;
          _localProgressMs = previousProgress;
          _errorMessage = e
              .toString()
              .replaceAll('NetworkConnectionException: ', '')
              .replaceAll('Exception: ', '');
        });
      }
    } finally {
      if (mounted) {
        setState(() => _isSendingAction = false);
        if (succeeded && current()) {
          // Breve respiro para que Spotify Web API refleje el cambio de pista y cola
          if (action == 'next' || action == 'previous') {
            await Future<void>.delayed(const Duration(milliseconds: 350));
          }
          if (current()) {
            await _fetchStatus(force: true);
          }
        }
        if (current()) {
          _startTimers();
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final isLandscape = constraints.maxWidth > constraints.maxHeight;
        final snap = _status;

        return AppBackground(
          child: Scaffold(
            backgroundColor: Colors.transparent,
            appBar: AppBar(
              backgroundColor: const Color(0xFF11141C).withOpacity(0.92),
              elevation: 0,
              toolbarHeight: isLandscape ? 42 : 52,
              title: Row(
                children: [
                  const BrandIcon(
                    name: 'Spotify',
                    size: 28,
                    borderRadius: 8,
                  ),
                  const SizedBox(width: 10),
                  Flexible(
                    child: Text(
                      'Spotify',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: isLandscape ? 14 : 16,
                        fontWeight: FontWeight.bold,
                        color: Colors.white,
                      ),
                    ),
                  ),
                  if (snap != null && !snap.connected) ...[
                    const SizedBox(width: 8),
                    _buildStatusPill(snap),
                  ],
                ],
              ),
              actions: [
                if (snap?.deviceName != null && isLandscape)
                  Center(
                    child: Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                          color: const Color(0xFF1E2436),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.speaker_rounded,
                                color: _spotifyGreen, size: 13),
                            const SizedBox(width: 4),
                            Text(
                              snap!.deviceName!,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Color(0xFFCBD5E1),
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                IconButton(
                  icon:
                      const Icon(Icons.refresh_rounded, color: Colors.white70),
                  tooltip: 'Actualizar Spotify',
                  onPressed: () => _fetchStatus(force: true),
                ),
              ],
            ),
            body: SafeArea(
              child: _buildBody(
                isLandscape: isLandscape,
                constraints: constraints,
              ),
            ),
          ),
        );
      },
    );
  }

  /// Muestra una píldora discreta ÚNICAMENTE si la API no está conectada o requiere atención.
  Widget _buildStatusPill(SpotifyStatusSnapshot s) {
    if (s.connected) return const SizedBox.shrink();
    final Color color;
    final String label;
    if (s.configured) {
      color = const Color(0xFFF59E0B);
      label = 'Reautorizar';
    } else {
      color = const Color(0xFF38BDF8);
      label = 'Modo Básico';
    }

    return AnimatedContainer(
      duration: AppMotion.duration(context, AppMotion.state),
      curve: AppMotion.standardCurve,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withOpacity(0.16),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withOpacity(0.5)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 5),
          SmoothStateSwitcher(
            child: Text(
              label,
              key: ValueKey(label),
              style: TextStyle(
                color: color,
                fontSize: 10.5,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBody({
    required bool isLandscape,
    required BoxConstraints constraints,
  }) {
    if (_isLoading && _status == null) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(color: _spotifyGreen),
            SizedBox(height: 14),
            Text(
              'Sincronizando con Spotify en tu PC...',
              style: TextStyle(color: Colors.white70),
            ),
          ],
        ),
      );
    }

    if (_errorMessage != null && _status == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.error_outline_rounded,
                  size: 46, color: Color(0xFFEF4444)),
              const SizedBox(height: 12),
              Text(
                _errorMessage!,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white),
              ),
              const SizedBox(height: 16),
              ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: _spotifyGreen,
                  foregroundColor: const Color(0xFF07140C),
                  minimumSize: const Size(150, 48),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                icon: const Icon(Icons.refresh_rounded),
                label: const Text('Reintentar',
                    style: TextStyle(fontWeight: FontWeight.bold)),
                onPressed: () => _fetchStatus(force: true),
              ),
            ],
          ),
        ),
      );
    }

    final snap = _status!;
    if (isLandscape) {
      return _buildLandscapeLayout(snap, constraints);
    }
    return _buildPortraitLayout(snap, constraints);
  }

  /// Distribución Horizontal (Landscape):
  /// - Izquierda (flex 5): Zona Principal (carátula, título/artista, barra progreso, controles, volumen).
  /// - Derecha (flex 5):
  ///   - Arriba (justo encima de la cola): Letra de la canción (cede espacio si no hay letra).
  ///   - Abajo a la derecha: Cola de reproducción.
  Widget _buildLandscapeLayout(
    SpotifyStatusSnapshot s,
    BoxConstraints constraints,
  ) {
    final hasLyrics = s.lyrics.available;
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            flex: 5,
            child: _buildMainPlayerCard(
              s,
              isLandscape: true,
              availableHeight: constraints.maxHeight - 66,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            flex: 5,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (hasLyrics)
                  Expanded(
                    flex: 5,
                    child: _buildLyricsPanel(s, compact: true),
                  )
                else
                  _buildCompactNoLyricsStrip(s),
                const SizedBox(height: 8),
                Expanded(
                  flex: hasLyrics ? 5 : 9,
                  child: _buildQueuePanel(s, compact: true),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Distribución Vertical (Portrait):
  /// - Superior: Zona Principal ergonómica a una mano (carátula, título, progreso, controles, volumen).
  /// - Inferior: Letra justo encima de la Cola de reproducción.
  Widget _buildPortraitLayout(
    SpotifyStatusSnapshot s,
    BoxConstraints constraints,
  ) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_errorMessage != null) ...[
            _buildInlineErrorBanner(_errorMessage!),
            const SizedBox(height: 10),
          ],
          _buildMainPlayerCard(
            s,
            isLandscape: false,
            availableHeight: constraints.maxHeight,
          ),
          const SizedBox(height: 12),
          _buildQueuePanel(s, compact: false, embeddedScroll: true),
          const SizedBox(height: 10),
          if (s.lyrics.available)
            SizedBox(
              height: 220,
              child: _buildLyricsPanel(s, compact: false),
            )
          else
            _buildCompactNoLyricsStrip(s),
          const SizedBox(height: 10),
        ],
      ),
    );
  }

  Widget _buildInlineErrorBanner(String message) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: const Color(0xFFEF4444).withOpacity(0.14),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFEF4444).withOpacity(0.45)),
      ),
      child: Row(
        children: [
          const Icon(Icons.wifi_off_rounded,
              color: Color(0xFFFCA5A5), size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Color(0xFFFECACA),
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMainPlayerCard(
    SpotifyStatusSnapshot s, {
    required bool isLandscape,
    required double availableHeight,
  }) {
    final artSize =
        isLandscape ? (availableHeight * 0.34).clamp(72.0, 132.0) : 188.0;
    final canFullApi = s.connected;
    final durationMs = s.durationMs > 0 ? s.durationMs : 1;
    final progressMs = _effectiveProgressMs.clamp(0, durationMs);
    final volumeVal = _isDraggingVolume
        ? _dragVolume.clamp(0.0, 100.0)
        : s.volumePercent.toDouble().clamp(0.0, 100.0);

    final trackKey =
        '${s.trackId ?? ''}_${s.title ?? ''}_${s.artist ?? ''}_${s.albumArtUrl ?? ''}';

    final content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (isLandscape)
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              _buildAlbumArt(s.albumArtUrl, size: artSize, keyId: trackKey),
              const SizedBox(width: 12),
              Expanded(
                child: _buildTrackMetadata(s, centered: false, compact: true),
              ),
              if (s.connected && s.hasActiveTrack) ...[
                const SizedBox(width: 6),
                _buildLikeButton(s),
              ],
            ],
          )
        else ...[
          Center(
            child:
                _buildAlbumArt(s.albumArtUrl, size: artSize, keyId: trackKey),
          ),
          const SizedBox(height: 14),
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              if (s.connected && s.hasActiveTrack) const SizedBox(width: 42),
              Expanded(
                child: _buildTrackMetadata(s, centered: true, compact: false),
              ),
              if (s.connected && s.hasActiveTrack) _buildLikeButton(s),
            ],
          ),
        ],

        if (s.setupHint != null && s.setupHint!.isNotEmpty) ...[
          SizedBox(height: isLandscape ? 8 : 10),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: _spotifyGreen.withOpacity(0.11),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: _spotifyGreen.withOpacity(0.32)),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Icon(Icons.info_outline_rounded,
                    color: _spotifyGreen, size: 16),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    s.setupHint!,
                    maxLines: isLandscape ? 2 : 3,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Color(0xFFCBD5E1),
                      fontSize: 11.5,
                      height: 1.3,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],

        SizedBox(height: isLandscape ? 6 : 12),

        // Barra de progreso interactiva + tiempos en tabularFigures
        SliderTheme(
          data: SliderTheme.of(context).copyWith(
            activeTrackColor: _spotifyGreen,
            inactiveTrackColor: const Color(0xFF252D42),
            thumbColor: Colors.white,
            overlayColor: _spotifyGreen.withOpacity(0.18),
            trackHeight: 4,
            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6.5),
          ),
          child: Slider(
            value: (s.hasActiveTrack && s.durationMs > 0)
                ? progressMs.toDouble()
                : 0.0,
            min: 0.0,
            max: (s.hasActiveTrack && s.durationMs > 0)
                ? s.durationMs.toDouble()
                : 1.0,
            onChanged: (canFullApi && s.hasActiveTrack && s.durationMs > 0)
                ? (v) {
                    setState(() {
                      _isDraggingSeek = true;
                      _dragSeekMs = v;
                    });
                  }
                : null,
            onChangeEnd: (canFullApi && s.hasActiveTrack && s.durationMs > 0)
                ? (v) {
                    final targetMs = v.round().clamp(0, s.durationMs);
                    setState(() {
                      _isDraggingSeek = false;
                      _syncProgressAnchor(targetMs);
                      _lastScrolledLyricIdx = -1;
                      _manualScrollPauseUntil = null;
                    });
                    _sendAction('seek', positionMs: targetMs);
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (mounted && _status != null) {
                        _maybeScrollToActiveLyric(_status!, force: true);
                      }
                    });
                  }
                : null,
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                SpotifyStatusSnapshot.formatDurationMs(
                    s.hasActiveTrack ? progressMs : 0),
                style: const TextStyle(
                  color: Color(0xFF94A3B8),
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  fontFeatures: _tabularFigures,
                ),
              ),
              if (s.deviceName != null && !isLandscape)
                Flexible(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    child: Text(
                      s.deviceName!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: _spotifyGreen,
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
              Text(
                SpotifyStatusSnapshot.formatDurationMs(
                    s.hasActiveTrack ? s.durationMs : 0),
                style: const TextStyle(
                  color: Color(0xFF94A3B8),
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  fontFeatures: _tabularFigures,
                ),
              ),
            ],
          ),
        ),

        SizedBox(height: isLandscape ? 8 : 14),

        // Controles principales cómodos a una mano
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: [
            _buildSecondaryControlButton(
              icon: Icons.shuffle_rounded,
              active: s.shuffleState,
              enabled: canFullApi && !_isSendingAction,
              tooltip: 'Aleatorio',
              onTap: () => _sendAction('toggle_shuffle'),
            ),
            _buildPrimaryTransportButton(
              icon: Icons.skip_previous_rounded,
              enabled: !_isSendingAction,
              size: isLandscape ? 44 : 50,
              iconSize: isLandscape ? 26 : 30,
              onTap: () => _sendAction('previous'),
            ),
            _buildPlayPauseButton(
              isPlaying: s.isPlaying,
              enabled: !_isSendingAction,
              size: isLandscape ? 54 : 64,
              onTap: () => _sendAction('play_pause'),
            ),
            _buildPrimaryTransportButton(
              icon: Icons.skip_next_rounded,
              enabled: !_isSendingAction,
              size: isLandscape ? 44 : 50,
              iconSize: isLandscape ? 26 : 30,
              onTap: () => _sendAction('next'),
            ),
            _buildSecondaryControlButton(
              icon: s.repeatState == 'track'
                  ? Icons.repeat_one_rounded
                  : Icons.repeat_rounded,
              active: s.repeatState != 'off',
              enabled: canFullApi && !_isSendingAction,
              tooltip: s.repeatState == 'track'
                  ? 'Repetir canción'
                  : (s.repeatState == 'context'
                      ? 'Repetir lista'
                      : 'Sin repetición'),
              onTap: () => _sendAction('cycle_repeat'),
            ),
          ],
        ),

        SizedBox(height: isLandscape ? 6 : 12),

        // Control rápido de volumen
        Row(
          children: [
            Icon(
              volumeVal <= 0
                  ? Icons.volume_off_rounded
                  : (volumeVal < 45
                      ? Icons.volume_down_rounded
                      : Icons.volume_up_rounded),
              color: canFullApi ? const Color(0xFFCBD5E1) : Colors.white30,
              size: 19,
            ),
            Expanded(
              child: SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  activeTrackColor:
                      canFullApi ? const Color(0xFF94A3B8) : Colors.white24,
                  inactiveTrackColor: const Color(0xFF232A3E),
                  thumbColor: canFullApi ? Colors.white : Colors.white38,
                  overlayColor: Colors.white.withOpacity(0.12),
                  trackHeight: 3,
                  thumbShape:
                      const RoundSliderThumbShape(enabledThumbRadius: 5.5),
                ),
                child: Slider(
                  value: volumeVal,
                  min: 0.0,
                  max: 100.0,
                  onChanged: canFullApi
                      ? (v) {
                          setState(() {
                            _isDraggingVolume = true;
                            _dragVolume = v;
                          });
                        }
                      : null,
                  onChangeEnd: canFullApi
                      ? (v) {
                          final volInt = v.round().clamp(0, 100);
                          setState(() {
                            _isDraggingVolume = false;
                            _dragVolume = volInt.toDouble();
                          });
                          _sendAction('set_volume', volumePercent: volInt);
                        }
                      : null,
                ),
              ),
            ),
            SizedBox(
              width: 38,
              child: Text(
                '${volumeVal.round()}%',
                textAlign: TextAlign.right,
                style: TextStyle(
                  color: canFullApi ? const Color(0xFFCBD5E1) : Colors.white30,
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  fontFeatures: _tabularFigures,
                ),
              ),
            ),
          ],
        ),
      ],
    );

    return Container(
      padding: EdgeInsets.all(isLandscape ? 12 : 16),
      decoration: BoxDecoration(
        color: _cardSurface.withOpacity(0.92),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: s.isPlaying ? _spotifyGreen.withOpacity(0.4) : _cardBorder,
        ),
      ),
      child: isLandscape ? SingleChildScrollView(child: content) : content,
    );
  }

  Widget _buildAlbumArt(
    String? artUrl, {
    required double size,
    required String keyId,
  }) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(18),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.45),
            blurRadius: 20,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(18),
        child: SmoothStateSwitcher(
          child: (artUrl != null && artUrl.startsWith('https://'))
              ? Image.network(
                  artUrl,
                  key: ValueKey(keyId),
                  width: size,
                  height: size,
                  fit: BoxFit.cover,
                  gaplessPlayback: true,
                  errorBuilder: (_, __, ___) => _buildArtPlaceholder(size),
                )
              : _buildArtPlaceholder(size, key: ValueKey('placeholder_$keyId')),
        ),
      ),
    );
  }

  Widget _buildArtPlaceholder(double size, {Key? key}) {
    return Container(
      key: key,
      width: size,
      height: size,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [
            _spotifyGreen.withOpacity(0.28),
            const Color(0xFF151926),
          ],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
      ),
      child: Center(
        child: Icon(
          Icons.music_note_rounded,
          size: size * 0.42,
          color: _spotifyGreen.withOpacity(0.85),
        ),
      ),
    );
  }

  Widget _buildTrackMetadata(
    SpotifyStatusSnapshot s, {
    required bool centered,
    required bool compact,
  }) {
    final title = s.hasActiveTrack
        ? (s.title ?? 'Reproduciendo en Spotify')
        : (s.connected
            ? 'Sin reproducción activa'
            : 'Control Multimedia Básico');
    final artist = s.hasActiveTrack
        ? (s.artist ?? 'Artista desconocido')
        : (s.connected
            ? 'Inicia una canción en Spotify para ver carátula, letra y cola'
            : 'Usa Anterior, Play/Pausa y Siguiente o enlaza Spotify en el PC');

    return SmoothStateSwitcher(
      child: Column(
        key: ValueKey('${title}_$artist'),
        crossAxisAlignment:
            centered ? CrossAxisAlignment.center : CrossAxisAlignment.start,
        children: [
          Text(
            title,
            textAlign: centered ? TextAlign.center : TextAlign.left,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: Colors.white,
              fontSize: compact ? 15.5 : 18,
              fontWeight: FontWeight.w800,
              letterSpacing: -0.2,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            artist,
            textAlign: centered ? TextAlign.center : TextAlign.left,
            maxLines: compact ? 2 : 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: const Color(0xFF94A3B8),
              fontSize: compact ? 12.5 : 13.5,
              fontWeight: FontWeight.w500,
            ),
          ),
          if (s.album != null && s.album!.isNotEmpty && !compact) ...[
            const SizedBox(height: 2),
            Text(
              s.album!,
              textAlign: centered ? TextAlign.center : TextAlign.left,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Color(0xFF64748B),
                fontSize: 11.5,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildPlayPauseButton({
    required bool isPlaying,
    required bool enabled,
    required double size,
    required VoidCallback onTap,
  }) {
    return SubtleTapScale(
      enabled: enabled,
      onTap: enabled ? onTap : null,
      child: AnimatedContainer(
        duration: AppMotion.duration(context, AppMotion.micro),
        curve: AppMotion.standardCurve,
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: enabled ? _spotifyGreen : _spotifyGreen.withOpacity(0.45),
          shape: BoxShape.circle,
          boxShadow: [
            BoxShadow(
              color: _spotifyGreen.withOpacity(isPlaying ? 0.36 : 0.2),
              blurRadius: isPlaying ? 16 : 8,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: Center(
          child: SmoothStateSwitcher(
            duration: AppMotion.micro,
            child: Icon(
              isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
              key: ValueKey(isPlaying),
              color: const Color(0xFF07140C),
              size: size * 0.56,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPrimaryTransportButton({
    required IconData icon,
    required bool enabled,
    required double size,
    required double iconSize,
    required VoidCallback onTap,
  }) {
    return SubtleTapScale(
      enabled: enabled,
      onTap: enabled ? onTap : null,
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: const Color(0xFF1C2233),
          shape: BoxShape.circle,
          border: Border.all(color: const Color(0xFF283149)),
        ),
        child: Icon(
          icon,
          color: enabled ? Colors.white : Colors.white38,
          size: iconSize,
        ),
      ),
    );
  }

  Widget _buildSecondaryControlButton({
    required IconData icon,
    required bool active,
    required bool enabled,
    required String tooltip,
    required VoidCallback onTap,
  }) {
    final activeColor = active ? _spotifyGreen : const Color(0xFF94A3B8);
    return Tooltip(
      message: tooltip,
      child: SubtleTapScale(
        enabled: enabled,
        onTap: enabled ? onTap : null,
        child: AnimatedContainer(
          duration: AppMotion.duration(context, AppMotion.micro),
          curve: AppMotion.standardCurve,
          width: 42,
          height: 42,
          decoration: BoxDecoration(
            color: active
                ? _spotifyGreen.withOpacity(0.16)
                : const Color(0xFF181D2B),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: active
                  ? _spotifyGreen.withOpacity(0.6)
                  : const Color(0xFF232A3E),
            ),
          ),
          child: Icon(
            icon,
            color: enabled ? activeColor : Colors.white24,
            size: 20,
          ),
        ),
      ),
    );
  }

  Widget _buildLikeButton(SpotifyStatusSnapshot s) {
    final liked = s.isLiked == true;
    final enabled = s.connected && s.hasActiveTrack && !_isSendingAction;
    return Tooltip(
      message: liked ? 'Quitar de Me gusta' : 'Guardar en Me gusta',
      child: SubtleTapScale(
        enabled: enabled,
        onTap: enabled ? () => _sendAction('toggle_like') : null,
        child: AnimatedContainer(
          duration: AppMotion.duration(context, AppMotion.micro),
          curve: AppMotion.standardCurve,
          width: 42,
          height: 42,
          decoration: BoxDecoration(
            color: liked
                ? _spotifyGreen.withOpacity(0.18)
                : const Color(0xFF181D2B),
            shape: BoxShape.circle,
            border: Border.all(
              color: liked
                  ? _spotifyGreen.withOpacity(0.7)
                  : const Color(0xFF232A3E),
            ),
          ),
          child: Center(
            child: SmoothStateSwitcher(
              duration: AppMotion.micro,
              child: Icon(
                liked ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                key: ValueKey(liked),
                color: liked ? _spotifyGreen : const Color(0xFFCBD5E1),
                size: 21,
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Panel de Letra de la canción — colocado justo encima de la cola.
  /// Resalta y centra suavemente la línea activa sin interferir con el scroll manual del usuario.
  Widget _buildLyricsPanel(
    SpotifyStatusSnapshot s, {
    required bool compact,
  }) {
    final lyrics = s.lyrics;
    _ensureLyricKeys(s);
    final activeIdx =
        lyrics.synced ? lyrics.activeLineIndex(_effectiveProgressMs) : -1;

    return Container(
      padding: EdgeInsets.all(compact ? 10 : 14),
      decoration: BoxDecoration(
        color: _cardSurface.withOpacity(0.92),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: _spotifyGreen.withOpacity(0.28)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.lyrics_rounded, color: _spotifyGreen, size: 17),
              const SizedBox(width: 7),
              const Text(
                'LETRA',
                style: TextStyle(
                  color: Color(0xFFCBD5E1),
                  fontSize: 11,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 1.0,
                ),
              ),
              const Spacer(),
              if (lyrics.synced)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: _spotifyGreen.withOpacity(0.15),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: const Text(
                    'Sincronizada',
                    style: TextStyle(
                      color: _spotifyGreen,
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          Expanded(
            child: NotificationListener<ScrollNotification>(
              onNotification: (notification) {
                if (notification is ScrollStartNotification &&
                    notification.dragDetails != null) {
                  _manualScrollPauseUntil =
                      DateTime.now().add(const Duration(seconds: 4));
                }
                return false;
              },
              child: lyrics.synced && lyrics.lines.isNotEmpty
                  ? SingleChildScrollView(
                      controller: _lyricsScrollController,
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: List<Widget>.generate(
                          lyrics.lines.length,
                          (idx) {
                            final line = lyrics.lines[idx];
                            final isActive = idx == activeIdx;
                            final isPast = activeIdx >= 0 && idx < activeIdx;
                            return Container(
                              key: idx < _lyricLineKeys.length
                                  ? _lyricLineKeys[idx]
                                  : null,
                              margin: const EdgeInsets.symmetric(vertical: 2),
                              padding: EdgeInsets.symmetric(
                                horizontal: isActive ? 8 : 4,
                                vertical: isActive ? 5 : 3,
                              ),
                              decoration: BoxDecoration(
                                color: isActive
                                    ? _spotifyGreen.withOpacity(0.14)
                                    : Colors.transparent,
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: AnimatedDefaultTextStyle(
                                duration: AppMotion.duration(
                                    context, AppMotion.micro),
                                curve: AppMotion.standardCurve,
                                style: TextStyle(
                                  color: isActive
                                      ? Colors.white
                                      : (isPast
                                          ? const Color(0xFF64748B)
                                          : const Color(0xFF94A3B8)),
                                  fontSize: isActive ? 14.5 : 13,
                                  fontWeight: isActive
                                      ? FontWeight.w800
                                      : FontWeight.w500,
                                  height: 1.4,
                                ),
                                child: Text(line.text),
                              ),
                            );
                          },
                        ),
                      ),
                    )
                  : SingleChildScrollView(
                      controller: _lyricsScrollController,
                      child: Text(
                        lyrics.plain,
                        style: const TextStyle(
                          color: Color(0xFFE2E8F0),
                          fontSize: 13.5,
                          height: 1.55,
                        ),
                      ),
                    ),
            ),
          ),
        ],
      ),
    );
  }

  /// Estado compacto discreto cuando no hay letra disponible, cediendo el espacio a la cola.
  Widget _buildCompactNoLyricsStrip(SpotifyStatusSnapshot s) {
    final text = s.hasActiveTrack
        ? 'Letra no disponible para esta pista'
        : 'La letra aparecerá aquí cuando esté disponible';

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: _cardSurface.withOpacity(0.75),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: _cardBorder),
      ),
      child: Row(
        children: [
          const Icon(Icons.lyrics_outlined, color: Color(0xFF64748B), size: 16),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Color(0xFF94A3B8),
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Panel de Cola de Reproducción — colocado abajo a la derecha (horizontal) o debajo de la letra (vertical).
  Widget _buildQueuePanel(
    SpotifyStatusSnapshot s, {
    required bool compact,
    bool embeddedScroll = false,
  }) {
    final items = s.queue;
    final header = Row(
      children: [
        const Icon(Icons.queue_music_rounded,
            color: Color(0xFF38BDF8), size: 18),
        const SizedBox(width: 7),
        const Text(
          'A CONTINUACIÓN • COLA',
          style: TextStyle(
            color: Color(0xFFCBD5E1),
            fontSize: 11,
            fontWeight: FontWeight.w800,
            letterSpacing: 1.0,
          ),
        ),
        const Spacer(),
        if (items.isNotEmpty)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
            decoration: BoxDecoration(
              color: const Color(0xFF1E2436),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(
              '${items.length}',
              style: const TextStyle(
                color: Color(0xFFCBD5E1),
                fontSize: 10.5,
                fontWeight: FontWeight.w700,
                fontFeatures: _tabularFigures,
              ),
            ),
          ),
      ],
    );

    Widget buildEmpty() {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 18),
        child: Center(
          child: Text(
            s.connected
                ? 'No hay próximas canciones en la cola.'
                : 'Enlaza Spotify en el Host para ver las próximas canciones en cola.',
            textAlign: TextAlign.center,
            style: const TextStyle(
              color: Color(0xFF64748B),
              fontSize: 12,
            ),
          ),
        ),
      );
    }

    return Container(
      padding: EdgeInsets.all(compact ? 10 : 14),
      decoration: BoxDecoration(
        color: _cardSurface.withOpacity(0.92),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: _cardBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: embeddedScroll ? MainAxisSize.min : MainAxisSize.max,
        children: [
          header,
          const SizedBox(height: 8),
          if (items.isEmpty)
            embeddedScroll ? buildEmpty() : Expanded(child: buildEmpty())
          else if (embeddedScroll)
            ListView.separated(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              itemCount: items.length,
              separatorBuilder: (_, __) => const SizedBox(height: 6),
              itemBuilder: (_, idx) => _buildQueueItemRow(items[idx], idx),
            )
          else
            Expanded(
              child: ListView.separated(
                itemCount: items.length,
                separatorBuilder: (_, __) => const SizedBox(height: 6),
                itemBuilder: (_, idx) => _buildQueueItemRow(items[idx], idx),
              ),
            ),
        ],
      ),
    );
  }

  int? _pendingQueueIndex;

  Future<void> _playQueueTrack(SpotifyQueueItem item, int index) async {
    final uri = item.playUri;
    final client = widget.controlClient;
    if (uri == null || _isSendingAction || !client.isConnected) return;
    final session = client.sessionIdentity;
    bool valid() =>
        mounted &&
        client == widget.controlClient &&
        client.isConnected &&
        session == client.sessionIdentity &&
        ModalRoute.of(context)?.isCurrent == true &&
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    if (!valid()) return;
    ++_stateEpoch;
    setState(() {
      _pendingQueueIndex = index;
      _isSendingAction = true;
    });
    try {
      final reply = await client.sendCommand(
          commandId: 'SPOTIFY_ACTION',
          payload: {'action': 'play_queue_track', 'track_uri': uri},
          sessionValid: valid,
          timeout: const Duration(seconds: 9));
      if (!valid()) return;
      if (reply['status'] != 'SUCCESS') {
        setState(() => _errorMessage =
            reply['message']?.toString() ?? 'Reproducción rechazada.');
      } else {
        await _fetchStatus(force: true);
      }
    } catch (_) {
      if (valid())
        setState(
            () => _errorMessage = 'Resultado desconocido. Actualiza Spotify.');
    } finally {
      if (mounted)
        setState(() {
          _pendingQueueIndex = null;
          _isSendingAction = false;
        });
    }
  }

  Widget _buildQueueItemRow(SpotifyQueueItem item, int index) {
    final enabled = item.playUri != null &&
        widget.controlClient.isConnected &&
        !_isSendingAction;
    return Semantics(
        button: true,
        enabled: enabled,
        child: Tooltip(
            message: item.playUri == null
                ? 'Pista no reproducible'
                : 'Reproducir ${item.title} de ${item.artist}',
            child: InkWell(
                onTap: enabled ? () => _playQueueTrack(item, index) : null,
                child: Container(
                  constraints: const BoxConstraints(minHeight: 48),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                  decoration: BoxDecoration(
                    color: const Color(0xFF191E2D).withOpacity(0.82),
                    borderRadius: BorderRadius.circular(11),
                    border: Border.all(color: const Color(0xFF232A3E)),
                  ),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 18,
                        child: Text(
                          '${index + 1}',
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            color: Color(0xFF64748B),
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            fontFeatures: _tabularFigures,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(7),
                        child: (item.albumArtUrl != null &&
                                item.albumArtUrl!.startsWith('https://'))
                            ? Image.network(
                                item.albumArtUrl!,
                                width: 36,
                                height: 36,
                                fit: BoxFit.cover,
                                errorBuilder: (_, __, ___) =>
                                    _buildQueueArtFallback(),
                              )
                            : _buildQueueArtFallback(),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              item.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 12.5,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(height: 1),
                            Text(
                              item.artist,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Color(0xFF94A3B8),
                                fontSize: 11,
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (item.durationMs > 0) ...[
                        const SizedBox(width: 8),
                        Text(
                          SpotifyStatusSnapshot.formatDurationMs(
                              item.durationMs),
                          style: const TextStyle(
                            color: Color(0xFF64748B),
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            fontFeatures: _tabularFigures,
                          ),
                        ),
                      ],
                      Icon(_pendingQueueIndex == index
                          ? Icons.hourglass_top
                          : item.playUri == null
                              ? Icons.block
                              : Icons.play_arrow),
                    ],
                  ),
                ))));
  }

  Widget _buildQueueArtFallback() {
    return Container(
      width: 36,
      height: 36,
      color: const Color(0xFF232A3E),
      child: const Icon(
        Icons.music_note_rounded,
        color: _spotifyGreen,
        size: 18,
      ),
    );
  }
}
