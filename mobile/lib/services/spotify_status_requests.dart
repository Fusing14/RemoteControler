/// Una sola lectura en vuelo. Cambiar de canal u ocultar Spotify invalida la lectura.
class SpotifyStatusRequests {
  Object? _channel;
  int _revision = 0;
  bool _initialized = false;
  int? _pending;

  bool update(Object? visibleChannel) {
    if (_initialized && identical(_channel, visibleChannel)) return false;
    _initialized = true;
    _channel = visibleChannel;
    _revision++;
    return true;
  }

  int? begin() {
    if (_channel == null || _pending != null) return null;
    return _pending = _revision;
  }

  bool current(int revision, Object? visibleChannel) =>
      revision == _revision &&
      visibleChannel != null &&
      identical(_channel, visibleChannel);

  /// Indica si el contexto cambió y necesita una lectura nueva al terminar la anterior.
  bool finish(int revision) {
    if (_pending != revision) return false;
    _pending = null;
    return _channel != null && _revision != revision;
  }
}
